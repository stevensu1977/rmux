# RMux

RMux 的目标是把远程连接、终端分屏、tmux 会话和编程 Agent 放进一个原生 macOS 工作区。当前可运行的部分是 Rust 核心和 CLI，可在 Linux 或 macOS 上通过 SSH 查看并接回已有的 tmux 会话。

## 快速开始

本机需要 Rust 和 OpenSSH 的 `ssh`、`sftp`。远端需要 tmux 3.4 或更新版本，登录用户应当能访问已有会话的 tmux socket。`--host` 接受 `~/.ssh/config` 中的主机别名或 `user@host`，SSH 密钥、跳板机和主机校验沿用 OpenSSH 配置。

```sh
cargo build --release --locked
target/release/rmux --host devbox tree
target/release/rmux --host devbox tree --json
target/release/rmux --host devbox preview %57 --lines 40
target/release/rmux --host devbox attach rmux
target/release/rmux --host devbox shell
target/release/rmux --host devbox sftp
```

从 `tree` 里选取实际的 pane ID 和会话名。`attach` 也接受形如 `'$0'` 的 session ID。用 tmux 的 detach 快捷键（默认 `Ctrl-b` 后按 `d`）退出客户端，远端进程会继续运行。

目标会话使用自定义 socket 时，在子命令前加 `--socket-name NAME` 或 `--socket-path PATH`。`tree --json` 会输出会话、窗口和 pane，包括前台命令、工作目录、pane 启动进程的 PID 和当前选中状态。

## 开发

```sh
cargo fmt --all --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

后续开发方向是 Swift/AppKit 与 `libghostty` 的原生界面、AWS Session Manager 连接，以及 RMux 启动的 Agent 的结构化事件和通知。
