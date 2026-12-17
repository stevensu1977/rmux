use std::process::{ExitStatus, Output};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};

use crate::RemoteConnection;
use crate::ssh::shell_quote;

mod channel;
mod crypto;
mod port;
mod protocol;
mod session;
mod terminal;

const COMMAND_DOCUMENT: &str = "AWS-StartInteractiveCommand";

#[derive(Debug)]
pub struct SsmConnection {
    target: String,
    region: Option<String>,
    profile: Option<String>,
}

impl SsmConnection {
    pub fn new(target: impl Into<String>) -> Result<Self> {
        let target = target.into();
        let valid = target
            .strip_prefix("i-")
            .is_some_and(|id| matches!(id.len(), 8 | 17) && is_hex(id))
            || target
                .strip_prefix("mi-")
                .is_some_and(|id| id.len() == 17 && is_hex(id));
        ensure!(
            valid,
            "SSM target must be an EC2 i-… or managed-node mi-… ID"
        );
        Ok(Self {
            target,
            region: None,
            profile: None,
        })
    }

    pub fn with_region(mut self, region: Option<String>) -> Self {
        self.region = region;
        self
    }
    pub fn with_profile(mut self, profile: Option<String>) -> Self {
        self.profile = profile;
        self
    }

    fn execute(&self, script: Option<&str>, interactive: bool) -> Result<Output> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        runtime.block_on(session::run(self, script, interactive, None))
    }
}

impl RemoteConnection for SsmConnection {
    fn forward(&self, config: &crate::forward::ForwardConfig) -> Result<()> {
        config.validate()?;
        crate::files::runtime()?.block_on(crate::forward::serve(
            config,
            |socket, stop| async move {
                let (wire, channel) = tokio::io::duplex(256 * 1024);
                // The transport task owns AWS cleanup even when the TCP client exits.
                let (bridge, session) = tokio::join!(
                    port::bridge(socket, wire),
                    session::run_port(self, config, channel, stop)
                );
                session?;
                bridge
            },
        ))
    }

    fn files(&self, command: &crate::files::FileCommand) -> Result<()> {
        crate::files::runtime()?.block_on(async {
            let (local, remote) = tokio::io::duplex(256 * 1024);
            // The remote agent's terminal path is not assumed to preserve arbitrary
            // binary bytes. The in-memory Python bridge frames SFTP as bounded ASCII.
            let bridge = format!("python3 -u -c {} \"$s\"", shell_quote(include_str!("ssm/file_bridge.py")));
            let script = format!(
                "s=\"\"; for p in /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server /usr/libexec/sftp-server /usr/lib/ssh/sftp-server; do if [ -x \"$p\" ]; then s=\"$p\"; break; fi; done; if [ -z \"$s\" ]; then echo 'RMux files require openssh-sftp-server' >&2; exit 127; fi; command -v python3 >/dev/null || exit 127; stty raw -echo || exit 125; exec {bridge}"
            );
            let script = format!("sh -c {}", shell_quote(&script));
            // Join rather than try_join: a file error closes the local stream, and the
            // session task still reaches its bounded TerminateSession cleanup.
            let (files, session) = tokio::join!(
                crate::files::run(local, command),
                session::run(self, Some(&script), false, Some(remote))
            );
            session?;
            files
        })
    }
    fn shell(&self) -> Result<ExitStatus> {
        Ok(self.execute(None, true)?.status)
    }
    fn sftp(&self) -> Result<ExitStatus> {
        bail!(
            "Interactive sftp is SSH-only. For native SSM use 'files list', 'files upload', or 'files download'."
        )
    }
    fn interactive(&self, args: &[&str]) -> Result<ExitStatus> {
        let script = format!("exec env TERM=xterm-256color {}", quote_command(args));
        Ok(self.execute(Some(&script), true)?.status)
    }
    fn output(&self, args: &[&str]) -> Result<Output> {
        let nonce = format!(
            "RMUX_SSM_{}_{}",
            std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos()
        );
        let output = self.execute(Some(&query_script(args, &nonce)), false)?;
        // Preserve arbitrary tmux bytes despite the remote pseudo-terminal's newline conversion.
        decode_query(output, &nonce)
    }
}

fn is_hex(value: &str) -> bool {
    value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn quote_command(args: &[&str]) -> String {
    args.iter()
        .map(|arg| shell_quote(arg))
        .collect::<Vec<_>>()
        .join(" ")
}

fn query_script(args: &[&str], nonce: &str) -> String {
    let script = format!(
        "umask 077; \
         command -v base64 >/dev/null 2>&1 || {{ echo 'rmux requires base64 on the SSM node' >&2; exit 127; }}; \
         d=$(mktemp -d /tmp/rmux-query.XXXXXX) || exit 125; \
         trap 'rm -rf -- \"$d\"' 0; \
         {} >\"$d/out\" 2>\"$d/err\"; result=$?; \
         printf '\\n{nonce}:BEGIN\\n%s\\n' \"$result\"; \
         base64 <\"$d/out\" || exit 125; \
         printf '\\n{nonce}:STDERR\\n'; \
         base64 <\"$d/err\" || exit 125; \
         printf '\\n{nonce}:END\\n'; exit \"$result\"",
        quote_command(args)
    );
    format!("sh -c {}", shell_quote(&script))
}

fn decode_query(output: Output, nonce: &str) -> Result<Output> {
    let text = String::from_utf8_lossy(&output.stdout);
    let lines = text.lines().collect::<Vec<_>>();
    let begin = format!("{nonce}:BEGIN");
    let stderr = format!("{nonce}:STDERR");
    let end = format!("{nonce}:END");
    let parse = || -> Option<Output> {
        let start = lines.iter().position(|line| *line == begin)?;
        let code: u8 = lines.get(start + 1)?.parse().ok()?;
        let err = lines[start + 2..].iter().position(|line| *line == stderr)? + start + 2;
        let stop = lines[err + 1..].iter().position(|line| *line == end)? + err + 1;
        let stdout = STANDARD.decode(lines[start + 2..err].concat()).ok()?;
        let stderr = STANDARD.decode(lines[err + 1..stop].concat()).ok()?;
        Some(Output {
            status: remote_status(code),
            stdout,
            stderr,
        })
    };
    parse().with_context(|| {
        // Session closure alone does not prove that the remote command completed.
        format!(
            "SSM query did not return a complete result ({}). Check AWS credentials, \
             target connectivity, and StartSession permission for {COMMAND_DOCUMENT}.\n{}{}",
            output.status,
            text.trim(),
            String::from_utf8_lossy(&output.stderr).trim()
        )
    })
}

#[cfg(unix)]
fn remote_status(code: u8) -> ExitStatus {
    use std::os::unix::process::ExitStatusExt;
    ExitStatus::from_raw(i32::from(code) << 8)
}

#[cfg(windows)]
fn remote_status(code: u8) -> ExitStatus {
    use std::os::windows::process::ExitStatusExt;
    ExitStatus::from_raw(u32::from(code))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    #[test]
    fn validates_instance_ids_without_accepting_options() {
        for target in ["i-0123456789abcdef0", "i-1234abcd", "mi-0123456789abcdef0"] {
            assert!(SsmConnection::new(target).is_ok());
        }
        for target in [
            "",
            "--endpoint-url=evil",
            "ubuntu@host",
            "i-z234abcd",
            "i-1",
        ] {
            assert!(SsmConnection::new(target).is_err());
        }
    }

    #[test]
    fn query_preserves_binary_unicode_status_and_pty_newlines() {
        let script = query_script(
            &[
                "sh",
                "-c",
                "printf '雪\\r\\n\\000\\033[31m'; printf 'error\\n' >&2; exit 7",
            ],
            "RMUX_TEST",
        );
        let mut output = Command::new("sh").args(["-c", &script]).output().unwrap();
        output.stdout = output
            .stdout
            .split(|byte| *byte == b'\n')
            .collect::<Vec<_>>()
            .join(&b"\r\n"[..]);
        let decoded = decode_query(output, "RMUX_TEST").unwrap();
        assert_eq!(decoded.status.code(), Some(7));
        assert_eq!(decoded.stdout, "雪\r\n\0\u{1b}[31m".as_bytes());
        assert_eq!(decoded.stderr, b"error\n");
    }

    #[test]
    fn rejects_missing_query_result_even_after_successful_session_close() {
        let output = Output {
            status: remote_status(0),
            stdout: Vec::new(),
            stderr: Vec::new(),
        };
        assert!(decode_query(output, "missing").is_err());
    }
}
