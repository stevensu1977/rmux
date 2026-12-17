use std::borrow::Cow;
use std::num::NonZeroU32;
use std::process::{ExitStatus, Output};

use anyhow::{Context, Result, bail, ensure};
use serde::Serialize;

use crate::RemoteConnection;

const PANE_FIELDS: &[&str] = &[
    "session_id",
    "session_name",
    "session_attached",
    "window_id",
    "window_index",
    "window_name",
    "window_active",
    "pane_id",
    "pane_index",
    "pane_active",
    "pane_current_command",
    "pane_current_path",
    "pane_pid",
];

#[derive(Debug, Serialize)]
pub struct Session {
    pub id: String,
    pub name: String,
    pub attached_clients: u32,
    pub windows: Vec<Window>,
}

#[derive(Debug, Serialize)]
pub struct Window {
    pub id: String,
    pub index: u32,
    pub name: String,
    pub active: bool,
    pub panes: Vec<Pane>,
}

#[derive(Debug, Serialize)]
pub struct Pane {
    pub id: String,
    pub index: u32,
    pub active: bool,
    pub command: String,
    pub cwd: String,
    pub pid: u32,
}

#[derive(Debug)]
pub enum TmuxSocket {
    Name(String),
    Path(String),
}

#[derive(Debug)]
pub struct Tmux<'a> {
    connection: &'a dyn RemoteConnection,
    socket: Option<TmuxSocket>,
}

impl<'a> Tmux<'a> {
    pub fn new(connection: &'a dyn RemoteConnection, socket: Option<TmuxSocket>) -> Self {
        Self { connection, socket }
    }

    pub fn list(&self) -> Result<Vec<Session>> {
        // tmux's n: modifier gives the byte length, so names and paths may
        // contain delimiters, newlines, or multi-byte characters.
        let format = PANE_FIELDS
            .iter()
            .map(|field| format!("#{{n:{field}}}:#{{{field}}}"))
            .collect::<String>();
        let mut args = vec!["env", "LC_ALL=C"];
        args.extend(self.args(&["list-panes", "-a", "-F", &format]));
        let output = self.connection.output(&args)?;

        if output.status.code() == Some(1) && missing_server(&output.stderr) {
            return Ok(Vec::new());
        }

        parse_tree(&checked_output("list-panes", output)?)
    }

    pub fn preview(&self, pane: &str, lines: NonZeroU32) -> Result<Vec<u8>> {
        ensure!(is_id(pane, '%'), "expected a tmux pane ID such as %57");
        let history = format!("-{lines}");
        let output = self.connection.output(&self.args(&[
            "capture-pane",
            "-p",
            "-S",
            &history,
            "-t",
            pane,
        ]))?;
        Ok(last_rows(checked_output("capture-pane", output)?, lines))
    }

    pub fn attach(&self, session: &str) -> Result<ExitStatus> {
        ensure!(!session.is_empty(), "tmux session must not be empty");
        let target = if is_id(session, '$') {
            session.to_owned()
        } else {
            // Use an exact name and quote a trailing tmux command delimiter.
            match session.strip_suffix(';') {
                Some(name) => format!("={name}\\;"),
                None => format!("={session}"),
            }
        };
        self.connection
            .interactive(&self.args(&["attach-session", "-t", &target]))
    }

    fn args<'b>(&'b self, command: &[&'b str]) -> Vec<&'b str> {
        // Non-interactive SSH sessions may start with a non-UTF-8 locale.
        let mut args = vec!["tmux", "-u"];
        match &self.socket {
            Some(TmuxSocket::Name(name)) => args.extend(["-L", name]),
            Some(TmuxSocket::Path(path)) => args.extend(["-S", path]),
            None => {}
        }
        args.extend_from_slice(command);
        args
    }
}

fn last_rows(mut output: Vec<u8>, lines: NonZeroU32) -> Vec<u8> {
    // capture-pane includes the unfilled rows below the prompt.
    while output.ends_with(b"\n\n") {
        output.pop();
    }
    if output == b"\n" {
        return Vec::new();
    }
    let rows = output.strip_suffix(b"\n").unwrap_or(&output);
    let start = rows
        .iter()
        .enumerate()
        .rev()
        .filter(|(_, byte)| **byte == b'\n')
        .nth(lines.get() as usize - 1)
        .map_or(0, |(index, _)| index + 1);
    output.split_off(start)
}

fn is_id(value: &str, prefix: char) -> bool {
    value.strip_prefix(prefix).is_some_and(|digits| {
        !digits.is_empty() && digits.bytes().all(|byte| byte.is_ascii_digit())
    })
}

fn missing_server(stderr: &[u8]) -> bool {
    String::from_utf8_lossy(stderr).lines().any(|line| {
        line.starts_with("no server running on ")
            || (line.starts_with("error connecting to ")
                && line.ends_with(" (No such file or directory)"))
    })
}

fn checked_output(operation: &str, output: Output) -> Result<Vec<u8>> {
    if output.status.success() {
        return Ok(output.stdout);
    }
    let diagnostic = String::from_utf8_lossy(&output.stderr);
    bail!(
        "remote tmux {operation} failed ({}): {}",
        output.status,
        diagnostic.trim()
    );
}

fn parse_tree(mut input: &[u8]) -> Result<Vec<Session>> {
    let mut sessions: Vec<Session> = Vec::new();

    while !input.is_empty() {
        let [
            session_id,
            session_name,
            attached,
            window_id,
            window_index,
            window_name,
            window_active,
            pane_id,
            pane_index,
            pane_active,
            command,
            cwd,
            pid,
        ] = read_row(&mut input).context("could not decode tmux pane list (tmux 3.4+ required)")?;
        let window_index = window_index.parse().context("invalid tmux window index")?;

        // list-panes -a groups rows by session and window link in index order.
        if sessions
            .last()
            .is_none_or(|session| session.id != session_id)
        {
            sessions.push(Session {
                id: session_id.into_owned(),
                name: session_name.into_owned(),
                attached_clients: attached.parse().context("invalid tmux client count")?,
                windows: Vec::new(),
            });
        }
        let windows = &mut sessions.last_mut().unwrap().windows;
        if windows
            .last()
            .is_none_or(|window| window.index != window_index)
        {
            windows.push(Window {
                id: window_id.into_owned(),
                index: window_index,
                name: window_name.into_owned(),
                active: window_active == "1",
                panes: Vec::new(),
            });
        }
        windows.last_mut().unwrap().panes.push(Pane {
            id: pane_id.into_owned(),
            index: pane_index.parse().context("invalid tmux pane index")?,
            active: pane_active == "1",
            command: command.into_owned(),
            cwd: cwd.into_owned(),
            pid: pid.parse().context("invalid tmux pane PID")?,
        });
    }

    Ok(sessions)
}

fn read_row<'a>(input: &mut &'a [u8]) -> Result<[Cow<'a, str>; PANE_FIELDS.len()]> {
    let mut fields = std::array::from_fn(|_| Cow::Borrowed(""));
    for field in &mut fields {
        let separator = input
            .iter()
            .position(|byte| *byte == b':')
            .context("missing field length")?;
        let length: usize = std::str::from_utf8(&input[..separator])?.parse()?;
        let (value, remaining) = input[separator + 1..]
            .split_at_checked(length)
            .context("incomplete tmux field")?;
        *field = String::from_utf8_lossy(value);
        *input = remaining;
    }
    *input = input
        .strip_prefix(b"\n")
        .context("missing tmux row delimiter")?;
    Ok(fields)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(fields: [&str; 13]) -> String {
        fields
            .map(|field| format!("{}:{field}", field.len()))
            .join("")
            + "\n"
    }

    #[test]
    fn groups_panes_and_keeps_linked_windows_in_their_sessions() {
        let cwd = "/tmp/雪\tproject\nwith a colon:";
        let first = row([
            "$0",
            "main",
            "1",
            "@0",
            "0",
            "編輯\n器",
            "1",
            "%7",
            "0",
            "1",
            "codex",
            cwd,
            "42",
        ]);
        let split = row([
            "$0",
            "main",
            "1",
            "@0",
            "0",
            "編輯\n器",
            "1",
            "%8",
            "1",
            "0",
            "zsh",
            "/tmp",
            "43",
        ]);
        let link = row([
            "$1",
            "other",
            "0",
            "@0",
            "3",
            "編輯\n器",
            "1",
            "%7",
            "0",
            "1",
            "codex",
            cwd,
            "42",
        ]);
        let tree = parse_tree((first + &split + &link).as_bytes()).unwrap();

        assert_eq!(tree.len(), 2);
        assert_eq!(tree[0].windows.len(), 1);
        assert_eq!(tree[0].windows[0].panes.len(), 2);
        assert_eq!(tree[0].windows[0].panes[0].cwd, cwd);
        assert_eq!(tree[1].windows[0].index, 3);
        assert_eq!(tree[1].windows[0].panes[0].id, "%7");
    }

    #[test]
    fn rejects_truncated_output() {
        assert!(parse_tree(b"2:$010:short").is_err());
    }

    #[test]
    fn preview_keeps_recent_rows_above_an_unfilled_viewport() {
        let two = NonZeroU32::new(2).unwrap();
        assert_eq!(
            last_rows(b"old\nnew\nprompt\n\n\n".to_vec(), two),
            b"new\nprompt\n"
        );
        assert_eq!(last_rows(b"\n\n".to_vec(), two), b"");
    }
}
