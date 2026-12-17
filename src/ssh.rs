use std::path::PathBuf;
use std::process::{Command, ExitStatus, Output};

use anyhow::{Context, Result, ensure};

use crate::RemoteConnection;

#[derive(Debug)]
pub struct SshConnection {
    host: String,
    batch: bool,
    identity_file: Option<PathBuf>,
}

impl SshConnection {
    pub fn new(host: impl Into<String>) -> Result<Self> {
        let host = host.into();
        ensure!(!host.trim().is_empty(), "SSH host must not be empty");
        Ok(Self {
            host,
            batch: false,
            identity_file: None,
        })
    }

    pub fn with_batch_mode(mut self, batch: bool) -> Self {
        self.batch = batch;
        self
    }

    pub fn with_identity_file(mut self, path: impl Into<PathBuf>) -> Self {
        self.identity_file = Some(path.into());
        self
    }

    fn command(&self, program: &str) -> Command {
        let mut command = Command::new(program);
        if let Some(path) = &self.identity_file {
            command.args(["-o", "IdentitiesOnly=yes", "-i"]).arg(path);
        }
        command
    }

    pub fn shell(&self) -> Result<ExitStatus> {
        self.command("ssh")
            .args(["--", &self.host])
            .status()
            .with_context(|| format!("could not start ssh for {}", self.host))
    }

    pub fn sftp(&self) -> Result<ExitStatus> {
        self.command("sftp")
            .args(["--", &self.host])
            .status()
            .with_context(|| format!("could not start sftp for {}", self.host))
    }

    pub(crate) fn output(&self, args: &[&str]) -> Result<Output> {
        let options: &[&str] = if self.batch {
            &["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]
        } else {
            &["-T"]
        };
        self.remote_command(options, args)
            .output()
            .with_context(|| format!("could not start ssh for {}", self.host))
    }

    pub(crate) fn interactive(&self, args: &[&str]) -> Result<ExitStatus> {
        self.remote_command(&["-t"], args)
            .status()
            .with_context(|| format!("could not start ssh for {}", self.host))
    }

    fn remote_command(&self, options: &[&str], args: &[&str]) -> Command {
        let script = args
            .iter()
            .map(|arg| shell_quote(arg))
            .collect::<Vec<_>>()
            .join(" ");

        // The remote login shell interprets the SSH command as one string.
        let mut command = self.command("ssh");
        command
            .args(options)
            .args(["-o", "RemoteCommand=none", "-o", "SessionType=default"])
            .args(["--", &self.host, &script]);
        command
    }
}

pub(crate) fn shell_quote(arg: &str) -> String {
    format!("'{}'", arg.replace('\'', "'\\''"))
}

impl RemoteConnection for SshConnection {
    fn forward(&self, config: &crate::forward::ForwardConfig) -> Result<()> {
        config.validate()?;
        crate::files::runtime()?.block_on(crate::forward::serve(config, |mut socket, mut stop| async move {
            let host = if config.remote_host.contains(':') {
                format!("[{}]", config.remote_host)
            } else { config.remote_host.clone() };
            let mut command = self.command("ssh");
            command.args([
                "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                "-o", "RemoteCommand=none", "-o", "SessionType=default",
                "-o", "ControlMaster=no", "-o", "ControlPath=none",
                "-W", &format!("{host}:{}", config.remote_port), "--", &self.host,
            ]);
            let mut child = tokio::process::Command::from(command)
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::inherit())
                .kill_on_drop(true).spawn().context("Could not start SSH forwarding")?;
            let mut stream = tokio::io::join(
                child.stdout.take().context("Missing SSH stdout")?,
                child.stdin.take().context("Missing SSH stdin")?,
            );
            let result = tokio::select! {
                result = tokio::io::copy_bidirectional(&mut socket, &mut stream) => result.map(|_| ()).context("SSH forwarding stream failed"),
                _ = stop.changed() => Ok(()),
            };
            drop(stream);
            if *stop.borrow() {
                let _ = child.kill().await;
                return Ok(());
            }
            let status = tokio::time::timeout(std::time::Duration::from_secs(3), child.wait()).await
                .context("SSH forwarding did not close")??;
            ensure!(status.success(), "SSH forwarding failed ({status}); check SSH authentication and the destination port");
            result
        }))
    }

    fn files(&self, request: &crate::files::FileCommand) -> Result<()> {
        crate::files::runtime()?.block_on(async {
            use tokio::signal::unix::{SignalKind, signal};
            let mut terminate = signal(SignalKind::terminate())?;
            let mut interrupt = signal(SignalKind::interrupt())?;
            let mut hangup = signal(SignalKind::hangup())?;
            // SFTP is carried by the SSH subsystem; it needs no shell or remote helper.
            let mut command = self.command("ssh");
            command.args([
                "-T",
                "-o",
                "BatchMode=yes",
                "-o",
                "ConnectTimeout=10",
                "-o",
                "RemoteCommand=none",
                "-o",
                "SessionType=subsystem",
                "-s",
                "--",
                &self.host,
                "sftp",
            ]);
            let mut child = tokio::process::Command::from(command)
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::inherit())
                .kill_on_drop(true)
                .spawn()
                .context("Could not start the SSH SFTP subsystem")?;
            let stream = tokio::io::join(
                child.stdout.take().context("Missing SFTP stdout")?,
                child.stdin.take().context("Missing SFTP stdin")?,
            );
            let result = tokio::select! {
                result = crate::files::run(stream, request) => result,
                _ = terminate.recv() => Err(anyhow::anyhow!("File transfer cancelled")),
                _ = interrupt.recv() => Err(anyhow::anyhow!("File transfer interrupted")),
                _ = hangup.recv() => Err(anyhow::anyhow!("File transfer closed")),
            };
            // Closing the protocol stream ends this subsystem only.
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), child.wait()).await;
            result
        })
    }
    fn shell(&self) -> Result<ExitStatus> {
        self.shell()
    }

    fn sftp(&self) -> Result<ExitStatus> {
        self.sftp()
    }

    fn output(&self, args: &[&str]) -> Result<Output> {
        self.output(args)
    }

    fn interactive(&self, args: &[&str]) -> Result<ExitStatus> {
        self.interactive(args)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_path_is_a_literal_argument_for_every_client() {
        let connection = SshConnection::new("ubuntu@host")
            .unwrap()
            .with_identity_file("/tmp/key with ' quotes.pem");
        for program in ["ssh", "sftp"] {
            let command = connection.command(program);
            assert_eq!(
                command.get_args().collect::<Vec<_>>(),
                [
                    "-o",
                    "IdentitiesOnly=yes",
                    "-i",
                    "/tmp/key with ' quotes.pem"
                ]
            );
        }
        let command = connection.remote_command(&["-T"], &["tmux", "list-sessions"]);
        assert_eq!(
            command.get_args().take(4).collect::<Vec<_>>(),
            [
                "-o",
                "IdentitiesOnly=yes",
                "-i",
                "/tmp/key with ' quotes.pem"
            ]
        );
        assert_eq!(
            SshConnection::new("host")
                .unwrap()
                .command("ssh")
                .get_args()
                .count(),
            0
        );
    }

    #[test]
    fn remote_shell_receives_literal_arguments() {
        let args = ["$12", "a b\t雪\n'$(printf changed)\\;", ""];
        let script = format!("printf '%s\\0' {}", args.map(shell_quote).join(" "));
        let output = Command::new("sh").args(["-c", &script]).output().unwrap();

        assert!(output.status.success());
        assert_eq!(output.stdout, (args.join("\0") + "\0").into_bytes());
    }
}
