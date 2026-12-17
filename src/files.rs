//! Bounded SFTP v3 client shared by OpenSSH and the native SSM data channel.
use anyhow::{Context, Result, bail, ensure};
use clap::Subcommand;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    io::Write,
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

const BLOCK: usize = 32 * 1024;
const WINDOW: usize = 16;
const MAX_PACKET: usize = 4 * 1024 * 1024;

#[derive(Debug, Subcommand)]
pub enum FileCommand {
    /// List a directory as JSON; defaults to the remote user's home.
    List {
        #[arg(default_value = ".")]
        path: String,
    },
    /// Upload a file. The destination is a full filename.
    Upload {
        local: PathBuf,
        remote: String,
        #[arg(long)]
        overwrite: bool,
    },
    /// Download a file. The destination is a full filename.
    Download {
        remote: String,
        local: PathBuf,
        #[arg(long)]
        overwrite: bool,
    },
    /// Create one directory.
    Mkdir { path: String },
    /// Rename a remote item without replacing another item.
    Rename { source: String, destination: String },
    /// Remove a file or an empty directory (never recursively).
    Remove {
        path: String,
        #[arg(long)]
        directory: bool,
    },
}

#[derive(Debug, Serialize)]
pub struct Entry {
    name: String,
    size: u64,
    modified: u32,
    permissions: u32,
    kind: &'static str,
}

#[derive(Default, Debug)]
struct Attrs {
    size: u64,
    modified: u32,
    permissions: u32,
}
impl Attrs {
    fn kind(&self) -> &'static str {
        match self.permissions & 0o170000 {
            0o040000 => "directory",
            0o120000 => "symlink",
            _ => "file",
        }
    }
}

pub fn runtime() -> Result<tokio::runtime::Runtime> {
    Ok(tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?)
}

fn emit(value: serde_json::Value) -> Result<()> {
    let mut output = std::io::stdout().lock();
    serde_json::to_writer(&mut output, &value)?;
    writeln!(output)?;
    output.flush()?;
    Ok(())
}

pub async fn run<T: AsyncRead + AsyncWrite + Unpin>(
    stream: T,
    command: &FileCommand,
) -> Result<()> {
    let mut client = Client::new(stream).await?;
    match command {
        FileCommand::List { path } => {
            let path = client.realpath(path).await?;
            let entries = client.list(&path).await?;
            emit(serde_json::json!({"path":path,"entries":entries}))?;
        }
        FileCommand::Upload {
            local,
            remote,
            overwrite,
        } => client.upload(local, remote, *overwrite).await?,
        FileCommand::Download {
            remote,
            local,
            overwrite,
        } => client.download(remote, local, *overwrite).await?,
        FileCommand::Mkdir { path } => {
            let mut data = vec![];
            string(&mut data, path.as_bytes());
            u32be(&mut data, 4);
            u32be(&mut data, 0o755);
            client.status(14, data).await?;
        }
        FileCommand::Rename {
            source,
            destination,
        } => client.rename(source, destination, false).await?,
        FileCommand::Remove { path, directory } => {
            let mut data = vec![];
            string(&mut data, path.as_bytes());
            client
                .status(if *directory { 15 } else { 13 }, data)
                .await?;
        }
    }
    Ok(())
}

struct Client<T> {
    stream: T,
    id: u32,
    posix_rename: bool,
    responses: BTreeMap<u32, Vec<u8>>,
}
impl<T: AsyncRead + AsyncWrite + Unpin> Client<T> {
    async fn new(stream: T) -> Result<Self> {
        let mut client = Self {
            stream,
            id: 0,
            posix_rename: false,
            responses: BTreeMap::new(),
        };
        client.send(&[1, 0, 0, 0, 3]).await?;
        let packet = client.recv().await?;
        let mut data = Cursor::new(&packet);
        ensure!(
            data.byte()? == 2 && data.u32()? == 3,
            "Remote server does not support SFTP v3"
        );
        while !data.0.is_empty() {
            let key = data.string()?;
            let value = data.string()?;
            if key == b"posix-rename@openssh.com" && value == b"1" {
                client.posix_rename = true;
            }
        }
        Ok(client)
    }
    async fn send(&mut self, packet: &[u8]) -> Result<()> {
        tokio::time::timeout(Duration::from_secs(30), async {
            self.stream.write_u32(packet.len() as u32).await?;
            self.stream.write_all(packet).await?;
            self.stream.flush().await
        })
        .await
        .context("File channel write timed out")??;
        Ok(())
    }
    async fn recv(&mut self) -> Result<Vec<u8>> {
        tokio::time::timeout(Duration::from_secs(30), async {
            let length =
                self.stream
                    .read_u32()
                    .await
                    .context("File channel closed before the response")? as usize;
            ensure!(
                (1..=MAX_PACKET).contains(&length),
                "Invalid SFTP packet length"
            );
            let mut packet = vec![0; length];
            self.stream.read_exact(&mut packet).await?;
            Ok(packet)
        })
        .await
        .context("File channel response timed out (requires a working sftp-server on the node)")?
    }
    async fn request(&mut self, kind: u8, payload: Vec<u8>) -> Result<Vec<u8>> {
        let id = self.queue_request(kind, payload).await?;
        self.response(id).await
    }
    async fn queue_request(&mut self, kind: u8, payload: Vec<u8>) -> Result<u32> {
        self.id = self.id.checked_add(1).context("SFTP request ID overflow")?;
        let mut packet = vec![kind];
        u32be(&mut packet, self.id);
        packet.extend(payload);
        self.send(&packet).await?;
        Ok(self.id)
    }
    async fn response(&mut self, id: u32) -> Result<Vec<u8>> {
        if let Some(response) = self.responses.remove(&id) {
            return Ok(response);
        }
        loop {
            let response = self.recv().await?;
            ensure!(response.len() >= 5, "Truncated SFTP response");
            let received = u32::from_be_bytes(response[1..5].try_into()?);
            if received == id {
                return Ok(response);
            }
            ensure!(
                received > id
                    && received <= self.id
                    && self.responses.len() < WINDOW
                    && !self.responses.contains_key(&received),
                "SFTP response ID mismatch"
            );
            self.responses.insert(received, response);
        }
    }
    async fn status(&mut self, kind: u8, payload: Vec<u8>) -> Result<()> {
        let packet = self.request(kind, payload).await?;
        check_status(&packet, false)?;
        Ok(())
    }
    async fn realpath(&mut self, path: &str) -> Result<String> {
        let mut data = vec![];
        string(&mut data, path.as_bytes());
        let packet = self.request(16, data).await?;
        expect(&packet, 104)?;
        let mut cursor = Cursor::new(&packet[5..]);
        ensure!(cursor.u32()? == 1, "Unexpected realpath result");
        Ok(std::str::from_utf8(cursor.string()?)
            .context("Remote path is not UTF-8")?
            .into())
    }
    async fn stat(&mut self, path: &str) -> Result<Attrs> {
        let mut data = vec![];
        string(&mut data, path.as_bytes());
        let packet = self.request(17, data).await?;
        expect(&packet, 105)?;
        attrs(&mut Cursor::new(&packet[5..]))
    }
    async fn open(&mut self, path: &str, flags: u32) -> Result<Vec<u8>> {
        let mut data = vec![];
        string(&mut data, path.as_bytes());
        u32be(&mut data, flags);
        // New temporary files are private. No remote umask widening.
        u32be(&mut data, 4);
        u32be(&mut data, 0o600);
        self.handle(3, data).await
    }
    async fn handle(&mut self, kind: u8, data: Vec<u8>) -> Result<Vec<u8>> {
        let packet = self.request(kind, data).await?;
        expect(&packet, 102)?;
        Ok(Cursor::new(&packet[5..]).string()?.to_vec())
    }
    async fn close(&mut self, handle: &[u8]) -> Result<()> {
        let mut data = vec![];
        string(&mut data, handle);
        self.status(4, data).await
    }
    async fn list(&mut self, path: &str) -> Result<Vec<Entry>> {
        let mut data = vec![];
        string(&mut data, path.as_bytes());
        let handle = self.handle(11, data).await?;
        let result = async {
            let mut entries = vec![];
            loop {
                let mut data = vec![];
                string(&mut data, &handle);
                let packet = self.request(12, data).await?;
                if packet[0] == 101 && check_status(&packet, true)? {
                    break;
                }
                expect(&packet, 104)?;
                let mut cursor = Cursor::new(&packet[5..]);
                let count = cursor.u32()?;
                ensure!(count <= 100_000, "Directory response is too large");
                for _ in 0..count {
                    let name = std::str::from_utf8(cursor.string()?)
                        .context("A filename is not UTF-8")?
                        .to_owned();
                    cursor.string()?; // server's display-only longname
                    let attrs = attrs(&mut cursor)?;
                    if name == "." || name == ".." {
                        continue;
                    }
                    ensure!(
                        !name.contains('/') && !name.contains('\0'),
                        "Invalid remote filename"
                    );
                    entries.push(Entry {
                        name,
                        size: attrs.size,
                        modified: attrs.modified,
                        permissions: attrs.permissions,
                        kind: attrs.kind(),
                    });
                    ensure!(
                        entries.len() <= 100_000,
                        "Directory exceeds 100,000 entries"
                    );
                }
            }
            entries.sort_by(|a, b| {
                (a.kind != "directory", a.name.to_lowercase())
                    .cmp(&(b.kind != "directory", b.name.to_lowercase()))
            });
            Ok(entries)
        }
        .await;
        let closed = self.close(&handle).await;
        let entries = result?;
        closed?;
        Ok(entries)
    }
    async fn read(&mut self, handle: &[u8], offset: u64) -> Result<Option<Vec<u8>>> {
        let mut data = vec![];
        string(&mut data, handle);
        data.extend(offset.to_be_bytes());
        u32be(&mut data, BLOCK as u32);
        let packet = self.request(5, data).await?;
        if packet[0] == 101 && check_status(&packet, true)? {
            return Ok(None);
        }
        expect(&packet, 103)?;
        let bytes = Cursor::new(&packet[5..]).string()?.to_vec();
        ensure!(
            !bytes.is_empty() && bytes.len() <= BLOCK,
            "Invalid SFTP data block"
        );
        Ok(Some(bytes))
    }
    async fn queue_write(&mut self, handle: &[u8], offset: u64, bytes: &[u8]) -> Result<u32> {
        let mut data = vec![];
        string(&mut data, handle);
        data.extend(offset.to_be_bytes());
        string(&mut data, bytes);
        self.queue_request(6, data).await
    }
    async fn read_batch(&mut self, handle: &[u8], offset: u64, total: u64) -> Result<Vec<u8>> {
        let mut pending = vec![];
        let mut position = offset;
        for _ in 0..WINDOW {
            if position >= total {
                break;
            }
            let count = (total - position).min(BLOCK as u64) as usize;
            let mut data = vec![];
            string(&mut data, handle);
            data.extend(position.to_be_bytes());
            u32be(&mut data, count as u32);
            pending.push((self.queue_request(5, data).await?, position, count));
            position += count as u64;
        }
        let mut batch = Vec::with_capacity((position - offset) as usize);
        let mut short = vec![];
        for (id, position, count) in pending {
            let packet = self.response(id).await?;
            expect(&packet, 103)?;
            let bytes = Cursor::new(&packet[5..]).string()?.to_vec();
            ensure!(
                !bytes.is_empty() && bytes.len() <= count,
                "Remote file changed during read"
            );
            if bytes.len() < count {
                short.push((batch.len(), position, count, bytes.len()));
            }
            batch.extend(&bytes);
            batch.resize(batch.len() + count - bytes.len(), 0);
        }
        // SFTP permits short reads. Fill the remainder after draining the pipeline.
        for (index, position, count, mut read) in short {
            while read < count {
                let bytes = self
                    .read(handle, position + read as u64)
                    .await?
                    .context("Remote file was truncated")?;
                let length = bytes.len().min(count - read);
                batch[index + read..index + read + length].copy_from_slice(&bytes[..length]);
                read += length;
            }
        }
        Ok(batch)
    }
    async fn rename(&mut self, source: &str, destination: &str, overwrite: bool) -> Result<()> {
        let mut data = vec![];
        if overwrite {
            ensure!(
                self.posix_rename,
                "Server cannot atomically replace files; choose a new filename"
            );
            string(&mut data, b"posix-rename@openssh.com");
        }
        string(&mut data, source.as_bytes());
        string(&mut data, destination.as_bytes());
        self.status(if overwrite { 200 } else { 18 }, data).await
    }
    async fn set_attributes(
        &mut self,
        path: &str,
        permissions: u32,
        modified: Option<u32>,
    ) -> Result<()> {
        let mut data = vec![];
        string(&mut data, path.as_bytes());
        u32be(&mut data, if modified.is_some() { 4 | 8 } else { 4 });
        // Preserve ordinary rwx permissions, never setuid, setgid or ownership.
        u32be(&mut data, permissions & 0o777);
        if let Some(modified) = modified {
            u32be(&mut data, modified);
            u32be(&mut data, modified);
        }
        self.status(9, data).await
    }
    async fn remote_hash(&mut self, path: &str, total: u64) -> Result<String> {
        ensure!(
            self.stat(path).await?.size == total,
            "Remote file size changed before verification"
        );
        let handle = self.open(path, 1).await?;
        let result = async {
            let mut offset = 0;
            let mut hash = Sha256::new();
            while offset < total {
                let bytes = self.read_batch(&handle, offset, total).await?;
                offset += bytes.len() as u64;
                ensure!(offset <= total, "Remote file changed during verification");
                hash.update(&bytes);
                progress(offset, total, "verifying")?;
            }
            ensure!(
                offset == total,
                "Remote file size changed during verification"
            );
            Ok(format!("{:x}", hash.finalize()))
        }
        .await;
        let closed = self.close(&handle).await;
        let hash = result?;
        closed?;
        ensure!(
            self.stat(path).await?.size == total,
            "Remote file size changed during verification"
        );
        Ok(hash)
    }
    async fn upload(&mut self, local: &Path, remote: &str, overwrite: bool) -> Result<()> {
        let mut options = tokio::fs::OpenOptions::new();
        options.read(true);
        #[cfg(unix)]
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
        let mut file = options
            .open(local)
            .await
            .context("Cannot open local regular file (symlinks are not followed)")?;
        let meta = file.metadata().await?;
        ensure!(meta.is_file(), "Select a regular file to upload");
        let total = meta.len();
        #[cfg(unix)]
        let permissions = {
            use std::os::unix::fs::PermissionsExt;
            meta.permissions().mode() & 0o777
        };
        #[cfg(not(unix))]
        let permissions = 0o600;
        let modified = meta
            .modified()
            .ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .and_then(|time| u32::try_from(time.as_secs()).ok());
        ensure!(
            !remote.ends_with('/'),
            "Destination must include a filename"
        );
        let parent =
            remote.rsplit_once('/').map_or(
                ".",
                |(parent, _)| if parent.is_empty() { "/" } else { parent },
            );
        let temporary = format!("{parent}/.rmux-{}.part", uuid::Uuid::new_v4());
        let handle = self.open(&temporary, 2 | 8 | 32).await?; // WRITE | CREAT | EXCL
        let result = async {
            let mut buffer = vec![0; BLOCK]; let mut offset = 0; let mut hash = Sha256::new();
            progress(0, total, "transferring")?;
            loop {
                let mut pending = vec![];
                for _ in 0..WINDOW {
                    let count = file.read(&mut buffer).await?;
                    if count == 0 { break; }
                    ensure!(offset + count as u64 <= total, "Local file changed during upload");
                    pending.push((self.queue_write(&handle, offset, &buffer[..count]).await?, count));
                    hash.update(&buffer[..count]); offset += count as u64;
                }
                if pending.is_empty() { break; }
                for (id, _) in pending { check_status(&self.response(id).await?, false)?; }
                progress(offset, total, "transferring")?;
            }
            ensure!(offset == total, "Local file changed during upload");
            self.close(&handle).await?;
            let digest = format!("{:x}", hash.finalize());
            ensure!(self.remote_hash(&temporary, total).await? == digest, "SHA-256 verification failed");
            self.set_attributes(&temporary, permissions, modified).await?;
            self.rename(&temporary, remote, overwrite).await?;
            emit(serde_json::json!({"event":"complete", "bytes":total,"total":total,"sha256":digest}))
        }.await;
        if result.is_err() {
            let _ = self.close(&handle).await;
            let mut data = vec![];
            string(&mut data, temporary.as_bytes());
            let _ = self.status(13, data).await;
        }
        result
    }
    async fn download(&mut self, remote: &str, local: &Path, overwrite: bool) -> Result<()> {
        let before = self.stat(remote).await?;
        ensure!(
            before.kind() == "file" && before.permissions & 0o170000 == 0o100000,
            "Select a regular file to download (symlinks are not followed)"
        );
        let parent = local
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let temporary = parent.join(format!(".rmux-{}.part", uuid::Uuid::new_v4()));
        let mut options = tokio::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        options.mode(0o600);
        let mut file = options.open(&temporary).await?;
        let result = async {
            let handle = self.open(remote, 1).await?;
            let read = async {
                let mut offset = 0; let mut hash = Sha256::new();
                progress(0, before.size, "transferring")?;
                while offset < before.size {
                    let bytes = self.read_batch(&handle, offset, before.size).await?;
                    offset += bytes.len() as u64;
                    ensure!(offset <= before.size, "Remote file changed during download");
                    file.write_all(&bytes).await?; hash.update(&bytes);
                    progress(offset, before.size, "transferring")?;
                }
                ensure!(offset == before.size, "Remote file size changed during download");
                Ok(format!("{:x}", hash.finalize()))
            }.await;
            let closed = self.close(&handle).await;
            let digest: String = read?; closed?;
            let after = self.stat(remote).await?;
            ensure!(after.size == before.size && after.modified == before.modified, "Remote file changed during download");
            file.sync_all().await?;
            progress(0, before.size, "verifying")?;
            let mut verify = tokio::fs::File::open(&temporary).await?;
            let mut hash = Sha256::new(); let mut bytes = vec![0; BLOCK]; let mut offset = 0;
            loop { let n = verify.read(&mut bytes).await?; if n == 0 { break; } hash.update(&bytes[..n]); offset += n as u64; progress(offset, before.size, "verifying")?; }
            ensure!(format!("{:x}", hash.finalize()) == digest, "Local SHA-256 verification failed");
            #[cfg(unix)] {
                use std::os::unix::fs::PermissionsExt;
                file.set_permissions(std::fs::Permissions::from_mode(before.permissions & 0o777)).await?;
            }
            let attributes = file.try_clone().await?.into_std().await;
            attributes.set_times(std::fs::FileTimes::new().set_modified(
                std::time::UNIX_EPOCH + Duration::from_secs(u64::from(before.modified))))?;
            if overwrite { tokio::fs::rename(&temporary, local).await?; }
            else { tokio::fs::hard_link(&temporary, local).await.context("Destination exists or cannot be created")?; tokio::fs::remove_file(&temporary).await?; }
            emit(serde_json::json!({"event":"complete", "bytes":before.size,"total":before.size,"sha256":digest}))
        }.await;
        if result.is_err() {
            let _ = tokio::fs::remove_file(&temporary).await;
        }
        result
    }
}

fn progress(bytes: u64, total: u64, phase: &str) -> Result<()> {
    emit(serde_json::json!({"event":"progress","bytes":bytes,"total":total,"phase":phase}))
}
fn u32be(out: &mut Vec<u8>, value: u32) {
    out.extend(value.to_be_bytes());
}
fn string(out: &mut Vec<u8>, value: &[u8]) {
    u32be(out, value.len() as u32);
    out.extend(value);
}
fn expect(packet: &[u8], kind: u8) -> Result<()> {
    if packet.first() == Some(&101) {
        check_status(packet, false)?;
    }
    ensure!(
        packet.first() == Some(&kind),
        "Unexpected SFTP response type"
    );
    Ok(())
}
fn check_status(packet: &[u8], allow_eof: bool) -> Result<bool> {
    ensure!(
        packet.len() >= 9 && packet[0] == 101,
        "Expected SFTP status"
    );
    let mut cursor = Cursor::new(&packet[5..]);
    let code = cursor.u32()?;
    if code == 0 {
        return Ok(false);
    }
    if code == 1 && allow_eof {
        return Ok(true);
    }
    let message = String::from_utf8_lossy(cursor.string()?).into_owned();
    bail!("SFTP error {code}: {message}")
}
struct Cursor<'a>(&'a [u8]);
impl<'a> Cursor<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self(bytes)
    }
    fn take(&mut self, count: usize) -> Result<&'a [u8]> {
        ensure!(count <= self.0.len(), "Truncated SFTP data");
        let (head, tail) = self.0.split_at(count);
        self.0 = tail;
        Ok(head)
    }
    fn byte(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }
    fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_be_bytes(self.take(4)?.try_into()?))
    }
    fn u64(&mut self) -> Result<u64> {
        Ok(u64::from_be_bytes(self.take(8)?.try_into()?))
    }
    fn string(&mut self) -> Result<&'a [u8]> {
        let count = self.u32()? as usize;
        self.take(count)
    }
}
fn attrs(cursor: &mut Cursor<'_>) -> Result<Attrs> {
    let flags = cursor.u32()?;
    ensure!(flags & !0x8000000f == 0, "Unsupported SFTP attributes");
    let mut attrs = Attrs::default();
    if flags & 1 != 0 {
        attrs.size = cursor.u64()?;
    }
    if flags & 2 != 0 {
        cursor.take(8)?;
    }
    if flags & 4 != 0 {
        attrs.permissions = cursor.u32()?;
    }
    if flags & 8 != 0 {
        cursor.u32()?;
        attrs.modified = cursor.u32()?;
    }
    if flags & 0x80000000 != 0 {
        let count = cursor.u32()?;
        ensure!(count <= 1024, "Too many SFTP extended attributes");
        for _ in 0..count {
            cursor.string()?;
            cursor.string()?;
        }
    }
    Ok(attrs)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_truncated_and_unbounded_attributes() {
        assert!(Cursor::new(&[0, 0, 0, 8, 1]).string().is_err());
        assert!(attrs(&mut Cursor::new(&[0, 0, 0, 1])).is_err());
        assert!(attrs(&mut Cursor::new(&[0x40, 0, 0, 0])).is_err());
    }
    #[tokio::test]
    async fn server_round_trip_verifies_binary_files_and_refuses_implicit_overwrite() {
        let server = ["/usr/libexec/sftp-server", "/usr/lib/openssh/sftp-server"]
            .into_iter()
            .find(|p| Path::new(p).exists());
        let Some(server) = server else {
            return;
        };
        let root = std::env::temp_dir().join(format!("rmux-files-check-{}", uuid::Uuid::new_v4()));
        tokio::fs::create_dir(&root).await.unwrap();
        let mut child = tokio::process::Command::new(server)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let stream = tokio::io::join(child.stdout.take().unwrap(), child.stdin.take().unwrap());
        let mut client = Client::new(stream).await.unwrap();
        let local = root.join("source ' 雪.bin");
        let remote = root.join("destination ' 雪.bin");
        let download = root.join("download.bin");
        let bytes = (0..100_000).map(|n| (n % 256) as u8).collect::<Vec<_>>();
        tokio::fs::write(&local, &bytes).await.unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            tokio::fs::set_permissions(&local, std::fs::Permissions::from_mode(0o751))
                .await
                .unwrap();
        }
        let original = std::fs::File::open(&local).unwrap();
        original
            .set_times(
                std::fs::FileTimes::new()
                    .set_modified(std::time::UNIX_EPOCH + Duration::from_secs(1_600_000_000)),
            )
            .unwrap();
        client
            .upload(&local, remote.to_str().unwrap(), false)
            .await
            .unwrap();
        assert!(
            client
                .upload(&local, remote.to_str().unwrap(), false)
                .await
                .is_err()
        );
        client
            .download(remote.to_str().unwrap(), &download, false)
            .await
            .unwrap();
        assert_eq!(tokio::fs::read(&download).await.unwrap(), bytes);
        assert_eq!(
            client
                .stat(remote.to_str().unwrap())
                .await
                .unwrap()
                .modified,
            1_600_000_000
        );
        let downloaded = tokio::fs::metadata(&download).await.unwrap();
        assert_eq!(
            downloaded
                .modified()
                .unwrap()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_secs(),
            1_600_000_000
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(downloaded.permissions().mode() & 0o777, 0o751);
        }
        assert!(
            client
                .download(remote.to_str().unwrap(), &download, false)
                .await
                .is_err()
        );
        assert_eq!(client.list(root.to_str().unwrap()).await.unwrap().len(), 3);
        drop(client);
        let _ = child.wait().await;
        tokio::fs::remove_dir_all(root).await.unwrap();
    }
}
