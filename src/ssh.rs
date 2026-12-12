use std::process::{Command, ExitStatus, Output};

use anyhow::{Context, Result, ensure};

#[derive(Debug)]
pub struct SshConnection {
    host: String,
    batch: bool,
}

impl SshConnection {
    pub fn new(host: impl Into<String>) -> Result<Self> {
        let host = host.into();
        ensure!(!host.trim().is_empty(), "SSH host must not be empty");
        Ok(Self { host, batch: false })
    }

    pub fn with_batch_mode(mut self, batch: bool) -> Self {
        self.batch = batch;
        self
    }

    pub fn shell(&self) -> Result<ExitStatus> {
        Command::new("ssh")
            .args(["--", &self.host])
            .status()
            .with_context(|| format!("could not start ssh for {}", self.host))
    }

    pub fn sftp(&self) -> Result<ExitStatus> {
        Command::new("sftp")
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
        let mut command = Command::new("ssh");
        command
            .args(options)
            .args(["-o", "RemoteCommand=none", "-o", "SessionType=default"])
            .args(["--", &self.host, &script]);
        command
    }
}

fn shell_quote(arg: &str) -> String {
    format!("'{}'", arg.replace('\'', "'\\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_shell_receives_literal_arguments() {
        let args = ["$12", "a b\t雪\n'$(printf changed)\\;", ""];
        let script = format!("printf '%s\\0' {}", args.map(shell_quote).join(" "));
        let output = Command::new("sh").args(["-c", &script]).output().unwrap();

        assert!(output.status.success());
        assert_eq!(output.stdout, (args.join("\0") + "\0").into_bytes());
    }
}
