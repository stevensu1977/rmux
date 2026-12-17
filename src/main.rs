use std::io::{self, Write};
use std::num::NonZeroU32;
use std::path::PathBuf;
use std::process::ExitCode;

use anyhow::Result;
use clap::{ArgGroup, Parser, Subcommand};
use rmux::{RemoteConnection, Session, SshConnection, SsmConnection, Tmux, TmuxSocket};

#[derive(Parser)]
#[command(version, about)]
#[command(group(ArgGroup::new("target").required(true).args(["host", "ssm_target"])))]
struct Cli {
    /// OpenSSH host alias or user@host.
    #[arg(long, value_name = "HOST")]
    host: Option<String>,

    /// Connect through native AWS Session Manager to an i-… or mi-… node.
    #[arg(long, value_name = "INSTANCE_ID")]
    ssm_target: Option<String>,

    /// AWS Region for SSM (otherwise use AWS SDK configuration).
    #[arg(long, requires = "ssm_target", conflicts_with = "host")]
    region: Option<String>,

    /// AWS profile for SSM (otherwise use the SDK default credential chain).
    #[arg(long = "profile", requires = "ssm_target", conflicts_with = "host")]
    aws_profile: Option<String>,

    /// Private key file, passed to OpenSSH and SFTP with -i.
    #[arg(
        long,
        value_name = "PATH",
        requires = "host",
        conflicts_with = "ssm_target"
    )]
    identity_file: Option<PathBuf>,

    /// Run tree and preview without SSH authentication prompts.
    #[arg(long)]
    batch: bool,

    /// Name of the remote tmux socket.
    #[arg(long, value_name = "NAME", conflicts_with = "socket_path")]
    socket_name: Option<String>,

    /// Full path to the remote tmux socket.
    #[arg(long, value_name = "PATH")]
    socket_path: Option<String>,

    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// List remote tmux sessions, windows, and panes.
    Tree {
        /// Output the session tree as JSON.
        #[arg(long)]
        json: bool,
    },
    /// Read the last rows of an existing tmux pane.
    Preview {
        /// Pane ID returned by tree (for example, %57).
        pane: String,

        /// Maximum number of rows to print, including visible rows.
        #[arg(long, default_value = "80")]
        lines: NonZeroU32,
    },
    /// Attach to an existing tmux session without detaching other clients.
    Attach {
        /// Exact session name or session ID returned by tree.
        session: String,
    },
    /// Open an interactive SSH or SSM shell.
    Shell,
    /// Open an interactive SFTP client.
    Sftp,
    /// Browse and transfer files over SFTP or native SSM.
    Files {
        #[command(subcommand)]
        command: rmux::files::FileCommand,
    },
    /// Forward a remote TCP port to 127.0.0.1 on this machine.
    Forward(rmux::forward::ForwardConfig),
    /// Verify that the selected remote connection can execute a command.
    Check,
}

fn main() -> ExitCode {
    match run(Cli::parse()) {
        Ok(code) => code,
        Err(error) => {
            eprintln!("rmux: {error:#}");
            ExitCode::FAILURE
        }
    }
}

fn run(cli: Cli) -> Result<ExitCode> {
    let connection: Box<dyn RemoteConnection> = if let Some(target) = cli.ssm_target {
        Box::new(
            SsmConnection::new(target)?
                .with_region(cli.region)
                .with_profile(cli.aws_profile),
        )
    } else {
        let mut ssh = SshConnection::new(cli.host.expect("clap requires a connection target"))?
            .with_batch_mode(cli.batch);
        if let Some(path) = cli.identity_file {
            ssh = ssh.with_identity_file(path);
        }
        Box::new(ssh)
    };
    let socket = cli
        .socket_name
        .map(TmuxSocket::Name)
        .or_else(|| cli.socket_path.map(TmuxSocket::Path));
    let tmux = Tmux::new(connection.as_ref(), socket);

    let status = match cli.command {
        Command::Tree { json } => {
            let sessions = tmux.list()?;
            let mut stdout = io::stdout().lock();
            if json {
                serde_json::to_writer_pretty(&mut stdout, &sessions)?;
                writeln!(stdout)?;
            } else {
                write_tree(&mut stdout, &sessions)?;
            }
            return Ok(ExitCode::SUCCESS);
        }
        Command::Preview { pane, lines } => {
            io::stdout()
                .lock()
                .write_all(&tmux.preview(&pane, lines)?)?;
            return Ok(ExitCode::SUCCESS);
        }
        Command::Attach { session } => tmux.attach(&session)?,
        Command::Shell => connection.shell()?,
        Command::Sftp => connection.sftp()?,
        Command::Files { command } => {
            connection.files(&command)?;
            return Ok(ExitCode::SUCCESS);
        }
        Command::Forward(config) => {
            connection.forward(&config)?;
            return Ok(ExitCode::SUCCESS);
        }
        Command::Check => {
            let output = connection.output(&["true"])?;
            anyhow::ensure!(output.status.success(), "Remote connection check failed");
            return Ok(ExitCode::SUCCESS);
        }
    };
    Ok(ExitCode::from(status.code().unwrap_or(1) as u8))
}

fn write_tree(out: &mut impl Write, sessions: &[Session]) -> io::Result<()> {
    if sessions.is_empty() {
        return writeln!(out, "No tmux sessions found.");
    }
    for session in sessions {
        writeln!(
            out,
            "{} {:?} ({} attached)",
            session.id, session.name, session.attached_clients
        )?;
        for window in &session.windows {
            let active = if window.active { " *" } else { "" };
            writeln!(
                out,
                "  {} {}:{:?}{active}",
                window.id, window.index, window.name
            )?;
            for pane in &window.panes {
                let active = if pane.active { " *" } else { "" };
                writeln!(
                    out,
                    "    {} {}{active} command={:?} pid={} cwd={:?}",
                    pane.id, pane.index, pane.command, pane.pid, pane.cwd
                )?;
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_transport_specific_options() {
        for args in [
            vec!["rmux", "--host", "devbox", "tree"],
            vec![
                "rmux",
                "--ssm-target",
                "i-1234abcd",
                "--profile",
                "dev",
                "--region",
                "us-west-2",
                "shell",
            ],
        ] {
            assert!(Cli::try_parse_from(args).is_ok());
        }
        for args in [
            vec!["rmux", "tree"],
            vec![
                "rmux",
                "--host",
                "devbox",
                "--ssm-target",
                "i-1234abcd",
                "tree",
            ],
            vec!["rmux", "--host", "devbox", "--profile", "dev", "tree"],
            vec!["rmux", "--host", "devbox", "--region", "us-west-2", "tree"],
            vec![
                "rmux",
                "--ssm-target",
                "i-1234abcd",
                "--identity-file",
                "/key",
                "tree",
            ],
        ] {
            assert!(
                Cli::try_parse_from(&args).is_err(),
                "unexpectedly accepted: {args:?}"
            );
        }
    }
}
