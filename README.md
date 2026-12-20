# RMux

**English** | [简体中文](README.zh.md)

[Changelog](CHANGELOG.md)

A native macOS workspace for SSH, AWS SSM, terminal splits, tmux sessions, file transfers, and port forwarding. Built with SwiftUI/AppKit and libghostty, with a Rust connection engine and CLI. The CLI also runs on Linux.

## Highlights

- **SSH and native AWS SSM** — reuse your existing connection settings and credentials. SSM connections require no Session Manager plugin.
- **Terminal tabs and splits** — tabs live in the window titlebar; each tab supports up to four terminals.
- **Duplicate tabs** — right-click a tab and choose **Duplicate** to reopen its connections and splits. Terminal and tmux tabs use distinct icons; tmux copies attach to the same remote session.
- **Reconnect tabs** — choose **Reconnect** below Duplicate after switching networks. The tab keeps its host and splits while rebuilding SSH or SSM connections. tmux reattaches the existing session; ordinary terminals start fresh shells.
- **Compact tmux sessions** — one row per session, with icons for Claude, Codex, Node, and other commands. Preview a pane or reattach to a session.
- **Independent Files workspace** — browse local and remote files side by side. Selecting a host automatically chooses SSH SFTP or native SSM transport.
- **SSH / SSM port forwarding** — save rules in advance and start them on demand to access remote TCP services locally.

## Screenshots

These are captures of the actual app rendered with mock data. All hosts, instance IDs, user paths, and session contents are examples; no real infrastructure or account information is shown.

### Hosts and tmux sessions

![RMux host overview and compact tmux session list with mock data](docs/images/workspace.png)

### Dual-pane file browser

![RMux local and SSM remote file browser with mock data](docs/images/files.png)

### Port forwarding

![RMux saved SSH and SSM port forwarding rules with mock data](docs/images/port-forwarding.png)

## macOS app

### Install

1. Download `RMux.zip` from [GitHub Releases](https://github.com/stevensu1977/rmux/releases).
2. Unzip it and drag `RMux.app` to **Applications**.
3. Open RMux and add an SSH or AWS SSM host.

The current release package supports **Apple Silicon (M-series), macOS 14 or later**. An Intel build is not included. Rust, Zig, and Xcode are not required to use the packaged app.

The prepared release package is **Developer ID signed and Apple notarized**, has a stapled notarization ticket, and has passed Gatekeeper verification. You do not need to install or manually trust a certificate or disable Gatekeeper. macOS may still show its standard first-launch confirmation for an app downloaded from the internet; choose **Open**.

Artifacts from the **macOS app** GitHub Actions workflow and default source builds use **ad hoc signing**. They do not automatically receive the release package's signing or notarization. For development builds, see [Apple's opening instructions](https://support.apple.com/en-us/102445); use the release package for regular installation.

### Build from source

Requires macOS 14 or later, Xcode, Rust 1.93 or later, and Zig 0.15.2. The first build downloads and compiles Ghostty v1.3.1.

Xcode also needs the Metal Toolchain. If `metal` is missing, install it with:

```sh
xcodebuild -downloadComponent MetalToolchain
```

Build and open the app:

```sh
bash macos/build.sh
open macos/.build/RMux.app
```

If Zig 0.15.2 cannot link against a newer Xcode SDK, select a compatible SDK for Ghostty only:

```sh
GHOSTTY_SDKROOT=/path/to/MacOSX15.5.sdk bash macos/build.sh
```

The app itself still builds with the current Xcode SDK.

### Local Developer ID signing

The build script defaults to ad hoc signing. If a Developer ID Application certificate and its private key are available in your local Keychain, select the signing identity through an environment variable:

```sh
RMUX_SIGN_IDENTITY="LOCAL_SIGNING_IDENTITY" bash macos/build.sh
ditto -c -k --keepParent macos/.build/RMux.app macos/.build/RMux.zip
```

Replace the placeholder with your local identity name or fingerprint and pass it only through the local environment. The script signs the embedded CLI and app separately, enables Hardened Runtime, requests a secure timestamp, and verifies the signature. Certificates, private keys, identity details, Team IDs, and notarization credentials do not need to be stored in the repository.

Developer ID signing and Apple notarization are separate steps. This build command does not submit for notarization. GitHub Actions continues to produce ad hoc development builds unless a signing identity is configured.

### Publish a GitHub release

Add release notes under **Unreleased** in `CHANGELOG.md` and commit your source changes, then run:

```sh
bash macos/release.sh 0.1.2 --publish
```

The script updates the app and CLI versions, moves the changelog into the new release, builds in an isolated directory, signs with a local Developer ID Application identity, notarizes using the `RMux` Keychain profile, and verifies the extracted ZIP. With `--publish`, it commits release metadata, pushes the current branch and version tag to `origin`, and uploads `RMux.zip` and `SHA256SUMS` with the changelog as release notes. GitHub CLI must be authenticated.

Omit `--publish` to prepare and inspect the package locally without committing or publishing. Commit the resulting version/changelog changes before rerunning with `--publish`. Set `RMUX_NOTARY_PROFILE` to use another Keychain profile, or `RMUX_SIGN_IDENTITY` if multiple signing identities are installed. Keep those values in your local environment.

If a run fails after updating versions, review and commit the generated metadata, then rerun the same version. The script reports the failed phase and log directory. Builds ignore global `CFLAGS`, `CPPFLAGS`, `CXXFLAGS`, and `LDFLAGS` and target macOS 14; the release verifies the minimum OS version of both bundled executables.

### Using the workspace

#### Hosts and connections

Click **Add a Host** or the sidebar **+**, enter a display name, and choose a connection type:

- **SSH:** use an OpenSSH host alias or `user@host`. Enter an **Identity file** path or use **Choose…** to select a private key such as a `.pem` file. Otherwise, RMux uses your OpenSSH configuration.
- **AWS SSM:** enter a managed instance ID (`i-…` or `mi-…`), AWS Region, and AWS profile. Leaving Region or profile blank uses the AWS SDK defaults. See [SSM connections](#ssm-connections) for credentials and permissions.

Host settings and the last selection are saved locally. RMux does not copy private key contents or AWS credentials into its settings. Older host settings migrate as SSH profiles. Right-click a host to edit or remove it.

The sidebar has **Hosts / Files / Port Forwarding** entry points. Selecting a host changes the workspace context without connecting automatically. Double-click the current host or click its chevron to collapse or expand it; all hosts can be collapsed while retaining connection and session state.

Click **Connect** to verify SSH / SSM access. **Find Sessions** and refresh are enabled only after a successful check, and remain disabled while disconnected, connecting, or after a failed check. Opening a terminal also starts host verification. Checks repeat every 15 seconds; closing the last terminal does not disable session discovery. A failed check disables discovery and clears stale results.

**Connected** means the latest host check succeeded; it does not indicate an open terminal or a permanent connection. **Disconnect** in the host context menu stops host checks. Terminals, file operations, and port forwarding manage their connections independently and keep running.

#### Tmux sessions

Sessions belong to the selected host's remote user and tmux socket. SSH and SSM can show different sessions on the same machine when they use different OS users.

Click the **Tmux Sessions** heading to collapse the whole section. Each host retains its collapse state, results, and filter during the current app run; refreshing does not expand the section.

Each session occupies one row with its name, current directory, and a Claude / Codex / Node or generic command icon. Filter by session name, window name, command, or path. Command icons are display hints inferred from the foreground command and window name.

Click a session to preview its active pane's last 80 lines, working directory, and PID. For sessions with multiple panes, use the **…** menu to select another pane; preview actions are also available in the context menu. Click **Open Session** in a preview or the session's attach icon to reattach in the embedded terminal.

Previews and terminals share the main content area. Close a preview with **×** or `⌘W`. Selecting a terminal tab restores that terminal and selects its saved host without restarting existing connections.

Hosts support the default tmux socket, a socket name (`-L`), or a socket path (`-S`). Discovery, preview, and attach use the same setting. Closing a terminal disconnects its client while the remote tmux session continues. Removing a host does not close its existing terminals; terminal tabs must be reopened after restarting the app.

#### Terminals

**Terminal** opens an SSH or SSM terminal tab for that host. Tabs, close buttons, and the new-tab button share the top titlebar, with horizontal scrolling when space is limited.

Use the toolbar to split horizontally or vertically, up to four terminals per tab. Drag dividers to resize panes. A new split uses the tab's original host and connection type, even if another host is selected in the sidebar.

When a terminal command exits, its output remains visible for diagnosing connection errors. Press any key or use `⌘W` to close that pane.

Text selection and copying use Ghostty's native behavior: drag to select text, double-click to select a word, or triple-click to select a line. Releasing the mouse copies the selection to the macOS clipboard automatically. `⌘C` also copies the current selection, and `⌘V` pastes. In applications that capture the mouse, such as tmux or Vim, hold `⇧` while selecting to use terminal selection.

tmux's **Copy / Copy and send to terminal** can write its selection to the macOS clipboard through OSC 52. Terminal applications can write text to the clipboard; clipboard read requests are denied. tmux must be configured to send clipboard copies to the outer terminal (`set-clipboard` set to `on` or `external`, with the `Ms` terminal capability available).

Hold `⌘` and click an HTTP or HTTPS link to open it in your system default browser. Links show a hand cursor and destination tooltip while Command is held. This works with plain URLs, Markdown URLs, wrapped URLs, and OSC 8 hyperlinks, including in tmux and other applications that capture the mouse.

#### Files

Open **Files** independently from the sidebar. The left pane immediately browses this Mac; the right **Select Host** pane searches saved hosts. Selecting a host connects independently: SSH uses SFTP and SSM uses native SSM file transfer. No terminal or prior host **Connect** check is required.

Click the remote host name to choose another host. The local directory stays unchanged, and each remote host retains its browsing state during the current app run. **Open in Files** from a host overview or context menu selects that host directly. Sidebar selection and terminal switching do not change the host already selected in Files.

The browser supports breadcrumbs, editable paths, back/forward/up navigation, sorting, filtering, hidden files, multiple selection, uploads, downloads, dropping local files to upload, new folders, renaming, and deletion of files and empty directories.

A shared queue shows transfers across hosts, speed, byte progress, checksum status, cancellation, and retry. Overwriting requires confirmation, and the destination is replaced only after transfer and verification complete. Jobs retain their original host configuration and paths, including on retry, even if you switch or edit hosts.

Closing Files leaves transfers running. Reopening restores the browser and queue; quitting the app stops transfers. See [File management and transfers](#file-management-and-transfers) for requirements and limits.

#### Port Forwarding

Open **Port Forwarding** to create a saved SSH or SSM rule, even while disconnected. Select a saved host, a local port, and a remote destination host and port, then choose **Start**. Forwarding establishes its own connection without an existing terminal or a prior host connection check.

Cards show listener state, active connections, and errors. Stop, edit, delete, copy the local address, or open it in a browser. Switching hosts or closing terminals or the management page leaves rules running. Quitting stops forwarding and waits for connection cleanup. Saved rules remain after restart but do not start automatically.

### Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘T` | New terminal tab for the host selected in the sidebar |
| `⌘D` / `⇧⌘D` | Split the current tab side by side / top and bottom |
| `⌘W` | Close the active forwarding page, Files view, preview, or terminal pane |
| `⇧⌘F` | Open Files and select a remote host there |
| `⇧⌘P` | Open Port Forwarding |
| `⇧⌘]` / `⇧⌘[` | Next / previous tab |
| `⌘R` | Refresh tmux sessions for the host selected in the sidebar |

SSH discovery and preview use non-interactive authentication. For first-use host key confirmation or authentication errors, open **Terminal**, complete the OpenSSH prompts, then use the host's **Retry** action and retry **Find Sessions**. Discovery requires a key or SSH agent usable without interactive prompts.

## CLI quick start

Build the CLI with Rust 1.93 or later. SSH connections require local OpenSSH `ssh` and `sftp`. Tmux operations require tmux 3.4 or later on the remote machine and permission to access the session's socket. `--host` accepts an alias from `~/.ssh/config` or `user@host`; keys, jump hosts, and host verification follow OpenSSH configuration.

```sh
cargo build --release --locked
target/release/rmux --host devbox tree
target/release/rmux --host devbox tree --json
target/release/rmux --host devbox preview %57 --lines 40
target/release/rmux --host devbox attach rmux
target/release/rmux --host devbox shell
target/release/rmux --host devbox sftp
target/release/rmux --host ubuntu@host --identity-file ~/keys/dev.pem tree
```

Use the actual pane IDs and session names returned by `tree`. `attach` also accepts a session ID such as `'$0'`. Detach using tmux's shortcut (by default, `Ctrl-b` followed by `d`) to leave remote processes running.

For a custom socket, place `--socket-name NAME` or `--socket-path PATH` before the subcommand. `tree --json` includes sessions, windows, and panes, with foreground commands, working directories, pane process PIDs, and active state.

The examples below use `rmux` as shorthand for `target/release/rmux` or a CLI installed on your `PATH`.

## SSM connections

RMux supports native AWS Systems Manager Session Manager without an SSH port or private key. Terminals, splits, tmux discovery, pane previews, attach, file management, and TCP forwarding all support SSM. Remote Linux / macOS systems are currently supported.

Connections use the **Rust AWS SDK and a TLS WebSocket data channel**. **Neither AWS CLI nor Session Manager plugin is required for RMux connections.** The official SDK credential chain supports environment variables, `~/.aws/config` / `~/.aws/credentials`, role profiles, `credential_process`, and existing IAM Identity Center (SSO) login caches. The app stores profile names, not AWS access keys or session tokens.

For SSO, first create a valid login cache with your organization's login tool, such as `aws sso login --profile NAME`. RMux does not currently provide the initial browser login flow. AWS CLI is an optional login tool and does not handle RMux terminal connections.

The target must be an online SSM managed node with SSM Agent, suitable instance permissions, and network access to the required services. The caller needs `ssm:StartSession` (including access to `AWS-StartInteractiveCommand`), `ssmmessages:OpenDataChannel`, and `ssm:TerminateSession` for their own sessions. Session Manager KMS encryption also requires `kms:GenerateDataKey` on the relevant key. RMux does not create or modify IAM permissions.

Replace the example instance ID, Region, and profile with your settings:

```sh
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 --profile dev shell
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 --profile dev tree --json
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 --profile dev preview %57
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 --profile dev attach rmux
```

The remote OS user is determined by Session Manager **Run As** settings, commonly `ssm-user`. To access a tmux session created over SSH, use the same OS user and socket. A socket path does not bypass filesystem permissions. RMux does not switch users or elevate privileges automatically. `--socket-name` and `--socket-path` also work with SSM.

Discovery and preview each start a short-lived SSM session. Queries need remote `sh`, `base64`, and `mktemp`, and have a 30-second data-channel query timeout. Credential loading, API requests, and connection setup have separate timeouts. Queries preserve command output and exit status; failed connections or incomplete output are reported as errors.

On close, cancellation, timeout, or protocol error, RMux closes the data channel and attempts to terminate the SSM session it created. Interrupted connections report an error; input is not replayed into a new session. See the [native SSM implementation notes (Chinese)](docs/ssm.md) for implementation details, verification scope, and references.

## File management and transfers

SSH connections use OpenSSH's `sftp` subsystem directly, including servers that allow only SFTP. They do not require a remote shell, Python, or parsing CLI output. Complete first-use SSH host verification and key or agent setup first; graphical operations use BatchMode and do not display terminal password prompts.

SSM connections use the same Rust SFTP v3 client over the native Session Manager data channel. The remote system needs **Python 3** and **openssh-sftp-server**. An in-memory Python standard-library bridge protects binary data from PTY byte processing. It installs no remote files, opens no listening port, and requires neither SSH keys nor a connection to an SSH server. The default directory and permissions belong to the Session Manager OS user.

```sh
rmux --host devbox files list /home/ubuntu
rmux --host devbox files upload ./video.mp4 /home/ubuntu/video.mp4
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 files list
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 files download /home/ssm-user/video.mp4 ./video.mp4
# Explicitly allow atomic replacement of an existing destination.
rmux --host devbox files upload --overwrite ./video.mp4 /home/ubuntu/video.mp4
```

Transfers use 32 KiB chunks with up to 16 requests in flight and bounded memory. They are independent of the 64 MiB tmux query output limit, and CLI progress is emitted as JSON Lines.

Uploads read the remote temporary file back to compute SHA-256, adding a readback transfer. Downloads hash received content, reread the local temporary file to verify its digest, and also check the remote size and modification time. Temporary files use private permissions and are renamed atomically after verification. Atomic overwrite requires server support for `posix-rename@openssh.com`.

Current limits:

- Transfers support regular files, directory browsing, and directory management. Recursive directory transfer and following symbolic links are not implemented. File names must be UTF-8.
- Temporary files start with `0600` permissions. Verified files preserve ordinary source read/write/execute permissions and modification time, excluding setuid/setgid, ownership, ACLs, and extended attributes.
- Cancelled or interrupted transfers do not publish a partial file as the final destination. Normal errors attempt temporary-file cleanup; connection loss or process termination may leave `.rmux-*.part` files, visible when hidden files are enabled.
- Retry starts from the beginning. The queue lasts only for the current app process.

The app icon's drawing source is `macos/Tools/GenerateIcon.swift`, with generated assets in `macos/Assets/`. The bundle includes a multi-resolution `.icns` for Dock, Finder, and the app switcher.

## Port forwarding

Expose a remote TCP service on **127.0.0.1** so only this machine can connect. Rules support a local port and remote destination address and port. Reverse forwarding, SOCKS, and UDP are not included.

```sh
# Local http://127.0.0.1:8080 → 127.0.0.1:3000 on the SSH host.
rmux --host devbox forward --local-port 8080 --remote-port 3000
# Local 8765 → port 8765 on the SSM node; no SSH or Session Manager plugin.
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 forward --local-port 8765 --remote-port 8765
# The destination is resolved and connected from the remote host.
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 forward --local-port 15432 --remote-host db.internal --remote-port 5432
```

The CLI stays in the foreground and emits JSON Lines status. Press `Ctrl-C` to stop it.

The local listener starts first; remote connections are created when a local client connects. **Listening** means the local port is ready, not that the remote destination is reachable. Authentication, permissions, and destination errors appear on the rule card. Each rule supports up to 16 concurrent TCP connections. Port conflicts are reported without taking over another process's listener.

SSH uses OpenSSH `-W` TCP channels and your existing keys, jump hosts, and host verification. Forwarding uses non-interactive authentication, so complete first-use SSH host verification in a terminal.

SSM uses `AWS-StartPortForwardingSession` or `AWS-StartPortForwardingSessionToRemoteHost`, with smux v1 binary streams implemented in Rust. It requires no remote Python, SFTP, or SSH service. The caller needs `ssm:StartSession` for the relevant document, data-channel access, and permission to terminate their own sessions. Native forwarding requires SSM Agent 3.1.1374.0 or later.

Each local TCP connection gets an independent SSH channel or SSM session. SSM sessions are created on demand and count toward AWS session quotas. Stopping closes the listener and existing streams, with bounded cleanup of SSM sessions created by RMux. Disconnected streams are not reconnected or replayed; new connections can retry. Saved rules contain destination settings and host references, not credentials.

## Development

```sh
cargo fmt --all --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
bash macos/test.sh  # GUI host, tmux collapse, icons, split, Files, and forwarding state checks.
macos/.build/RMux.app/Contents/MacOS/RMuxApp --selection-copy-check  # Native clipboard checks; build the app first.
macos/.build/RMux.app/Contents/MacOS/RMuxApp --link-open-check       # Native link checks; no browser is launched.
```

Future work includes structured events and notifications for agents launched by RMux.

## License and acknowledgments

RMux is licensed under [MIT](LICENSE). See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for bundled Ghostty licensing, other dependencies, and reference projects, and [docs/ssm.md](docs/ssm.md) for native SSM protocol implementation notes.
