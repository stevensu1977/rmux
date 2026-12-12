# RMux

RMux 的目标是把远程连接、终端分屏、tmux 会话和编程 Agent 放进一个原生 macOS 工作区。macOS 应用用 SwiftUI/AppKit 和 libghostty 提供终端标签页，Linux 和 macOS 都可以通过 Rust CLI 查看并接回已有的 tmux 会话。

## macOS 应用

GitHub Actions 的 **macOS app** 工作流提供适用于 Apple Silicon、macOS 14 及更新版本的 `RMux.zip`。解压后打开 `RMux.app`。开发包使用 ad hoc 签名，尚未经过 Apple 公证。

如果 macOS 提示无法验证开发者，先尝试打开 `RMux.app`，再前往 **系统设置 → 隐私与安全性**，找到 RMux 的拦截提示并点 **仍要打开**。这个例外只适用于 RMux，本机无需安装证书。 [Apple 的打开步骤](https://support.apple.com/zh-cn/102445)

### 从源码构建

需要 macOS 14 或更新版本、Xcode、Rust 与 Zig 0.15.2。首次构建会下载并编译 Ghostty v1.3.1。

```sh
bash macos/build.sh
open macos/.build/RMux.app
```

### 连接主机

输入 OpenSSH 主机别名或 `user@host`，点击 **Find Sessions** 查看 tmux 会话。展开会话和窗口后，点击 pane 查看最近输出；点击会话旁的 attach 图标可以在新终端标签页接回。**SSH** 和 **SFTP** 也会在标签页打开。

会话发现和预览使用无交互 SSH。如果看到首次连接的主机校验或身份验证失败，先通过 **SSH** 标签页建立连接并根据 OpenSSH 的提示操作，然后重试 **Find Sessions**。查询需要可无交互使用的密钥或 SSH agent。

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

后续开发方向包括 AWS Session Manager、交互式终端分屏，以及 RMux 启动的 Agent 的结构化事件和通知。
