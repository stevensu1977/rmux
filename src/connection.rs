use std::fmt::Debug;
use std::process::{ExitStatus, Output};

use anyhow::Result;

/// Commands run as the user selected by the transport's authentication settings.
pub trait RemoteConnection: Debug {
    fn shell(&self) -> Result<ExitStatus>;
    fn sftp(&self) -> Result<ExitStatus>;
    fn output(&self, args: &[&str]) -> Result<Output>;
    fn interactive(&self, args: &[&str]) -> Result<ExitStatus>;
    fn forward(&self, config: &crate::forward::ForwardConfig) -> Result<()> {
        let _ = config;
        anyhow::bail!("Port forwarding is unavailable for this connection")
    }
    fn files(&self, command: &crate::files::FileCommand) -> Result<()> {
        let _ = command;
        anyhow::bail!("File operations are unavailable for this connection")
    }
}
