//! Local TCP forwarding. The listener is always private to this machine.
use std::future::Future;
use std::io::{self, Write};
use std::num::NonZeroU16;

use anyhow::{Context, Result, ensure};
use clap::Args;
use futures_util::{StreamExt, stream::FuturesUnordered};
use serde::Serialize;
use tokio::net::{TcpListener, TcpStream};
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::watch;

#[derive(Args, Clone, Debug)]
pub struct ForwardConfig {
    /// Port to listen on at 127.0.0.1.
    #[arg(long)]
    pub local_port: NonZeroU16,
    /// Destination resolved and reached from the SSH host or SSM node.
    #[arg(long, default_value = "127.0.0.1")]
    pub remote_host: String,
    /// Destination TCP port.
    #[arg(long)]
    pub remote_port: NonZeroU16,
}

impl ForwardConfig {
    pub fn validate(&self) -> Result<()> {
        ensure!(
            !self.remote_host.is_empty()
                && self.remote_host.len() <= 253
                && self
                    .remote_host
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric()
                        || matches!(b, b'.' | b'-' | b':' | b'_' | b'%')),
            "Destination must be a hostname or IP address without brackets, whitespace or options"
        );
        Ok(())
    }
}

#[derive(Serialize)]
struct Event<'a> {
    event: &'a str,
    local_port: u16,
    active: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
}

fn emit(config: &ForwardConfig, event: &str, active: usize, message: Option<String>) -> Result<()> {
    let mut out = io::stdout().lock();
    serde_json::to_writer(
        &mut out,
        &Event {
            event,
            local_port: config.local_port.get(),
            active,
            message,
        },
    )?;
    writeln!(out)?;
    out.flush()?;
    Ok(())
}

/// Each accepted TCP connection owns its transport and its cancellation cleanup.
/// A disconnected stream is never replayed or transparently reconnected.
pub(crate) async fn serve<F, Fut>(config: &ForwardConfig, connect: F) -> Result<()>
where
    F: Fn(TcpStream, watch::Receiver<bool>) -> Fut,
    Fut: Future<Output = Result<()>>,
{
    config.validate()?;
    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut hangup = signal(SignalKind::hangup())?;
    let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, config.local_port.get()))
        .await
        .with_context(|| {
            format!(
                "Could not listen on 127.0.0.1:{}; the port may already be in use",
                config.local_port
            )
        })?;
    let (stop, _) = watch::channel(false);
    let mut clients = FuturesUnordered::new();
    let result: Result<()> = async {
        emit(config, "listening", 0, None)?;
        loop {
            tokio::select! {
                accepted = listener.accept(), if clients.len() < 16 => {
                    let (socket, _) = accepted?;
                    socket.set_nodelay(true)?;
                    clients.push(connect(socket, stop.subscribe()));
                    emit(config, "connections", clients.len(), None)?;
                }
                Some(result) = clients.next(), if !clients.is_empty() => {
                    emit(config, if result.is_ok() { "connections" } else { "connection_error" },
                        clients.len(), result.err().map(|error| format!("{error:#}")))?;
                }
                _ = terminate.recv() => break,
                _ = interrupt.recv() => break,
                _ = hangup.recv() => break,
            }
        }
        Ok(())
    }
    .await;
    drop(listener);
    let _ = stop.send(true);
    // Do not drop SSM futures before their TerminateSession cleanup has finished.
    while clients.next().await.is_some() {}
    result?;
    emit(config, "stopped", 0, None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn destination_is_never_interpreted_as_shell_or_ssh_options() {
        let mut config = ForwardConfig {
            local_port: NonZeroU16::new(8080).unwrap(),
            remote_host: String::new(),
            remote_port: NonZeroU16::new(80).unwrap(),
        };
        for host in ["127.0.0.1", "::1", "db.internal", "test-host"] {
            config.remote_host = host.into();
            assert!(config.validate().is_ok());
        }
        for host in [
            "",
            "foo bar",
            "[::1]",
            "a;id",
            "$(id)",
            "a/b",
            "-o ProxyCommand=sh",
        ] {
            config.remote_host = host.into();
            assert!(config.validate().is_err());
        }
    }
}
