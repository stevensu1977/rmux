use std::io::{self, Write};
use std::num::NonZeroU32;
use std::process::ExitCode;

use anyhow::Result;
use clap::{Parser, Subcommand};
use rmux::{Session, SshConnection, Tmux, TmuxSocket};

#[derive(Parser)]
#[command(version, about)]
struct Cli {
    /// OpenSSH host alias or user@host.
    #[arg(long, value_name = "HOST")]
    host: String,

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
    /// Open an interactive SSH shell.
    Shell,
    /// Open an interactive SFTP client.
    Sftp,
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
    let connection = SshConnection::new(cli.host)?.with_batch_mode(cli.batch);
    let socket = cli
        .socket_name
        .map(TmuxSocket::Name)
        .or_else(|| cli.socket_path.map(TmuxSocket::Path));
    let tmux = Tmux::new(&connection, socket);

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
