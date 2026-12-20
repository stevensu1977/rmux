# RMux

[English](README.md) | **简体中文**

[更新日志](CHANGELOG.md)

RMux 是一个原生 macOS 远程工作区，集成 SSH、AWS SSM、终端分屏、tmux 会话、文件传输与端口转发。macOS 应用使用 SwiftUI/AppKit 和 libghostty，底层连接与 CLI 使用 Rust；Linux 和 macOS 均可通过 CLI 查看并接回已有的 tmux 会话。

## 功能概览

- **SSH 与原生 AWS SSM**：复用现有连接配置和凭证，SSM 连接无需 Session Manager plugin。
- **终端标签页与分屏**：标签页集成于顶部标题栏，每个标签页最多四个终端。
- **复制标签页**：右键标签选择 **Duplicate**，新开相同主机连接并保留分屏方向；普通终端与 tmux 使用不同图标，复制 tmux 标签会接入同一远端会话。
- **重新连接**：切换网络后，右键标签选择 Duplicate 下方的 **Reconnect**，在原标签中重建 SSH 或 SSM 连接并保留主机和分屏。tmux 重新附着原会话；普通终端打开新的 shell。
- **精简的 tmux 会话列表**：每个会话一行，用图标区分 Claude、Codex、Node 和其他命令，支持预览与接回。
- **独立 Files 入口**：双栏浏览本机与远端，按主机自动选择 SSH SFTP 或 SSM 文件传输。
- **SSH / SSM 端口转发**：提前保存规则，按需启动，将远程 TCP 服务映射到本机。

## 界面预览

以下为真实应用使用模拟数据渲染的界面。所有主机、实例 ID、用户路径和会话内容均为示例，不含真实基础设施或账户信息。

### 主机与 tmux 会话

![RMux 主机概览与精简的 tmux 会话列表，使用模拟数据](docs/images/workspace.png)

### 双栏文件管理

![RMux 本机与 SSM 远端双栏文件管理器，使用模拟数据](docs/images/files.png)

### 端口转发

![RMux SSH 与 SSM 端口转发规则，使用模拟数据](docs/images/port-forwarding.png)

## macOS 应用

### 安装

1. 从 [GitHub Releases](https://github.com/stevensu1977/rmux/releases) 下载 `RMux.zip`。
2. 解压，将 `RMux.app` 拖入 **Applications（应用程序）**。
3. 打开 RMux，添加 SSH 或 AWS SSM 主机。

当前发布包支持 **Apple Silicon（M 系列），macOS 14 或更新版本**，不包含 Intel 版本。使用发布包无需安装 Rust、Zig 或 Xcode。

当前准备的正式发布包已完成 **Developer ID 签名、Apple 公证及公证票据附加**，并通过 Gatekeeper 验证。无需安装或手动信任证书，也无需关闭 Gatekeeper。首次启动仍可能出现 macOS 标准的“从互联网下载，是否打开”确认，点击 **打开** 即可。

GitHub Actions 的 **macOS app** 工作流产物和默认源码构建使用 **ad hoc 签名**，不会自动获得正式发布包的签名与公证。如需自行使用开发包，可参考 [Apple 的打开步骤](https://support.apple.com/zh-cn/102445)；普通用户应优先使用正式发布包。

### 从源码构建

需要 macOS 14 或更新版本、Xcode、Rust 1.93 或更新版本与 Zig 0.15.2。首次构建会下载并编译 Ghostty v1.3.1。
Xcode 还需要 Metal Toolchain；若提示缺少 `metal`，执行 `xcodebuild -downloadComponent MetalToolchain` 安装。

```sh
bash macos/build.sh
open macos/.build/RMux.app
```

如果新版 Xcode SDK 与 Zig 0.15.2 链接不兼容，可以通过 `GHOSTTY_SDKROOT=/path/to/MacOSX15.5.sdk bash macos/build.sh` 仅为 Ghostty 指定兼容 SDK；应用本身仍使用当前 Xcode 编译。

### 本地 Developer ID 签名

构建脚本默认使用 ad hoc 签名。已在本机钥匙串配置 Developer ID Application 证书及配套私钥时，可通过环境变量选择本地签名身份：

```sh
RMUX_SIGN_IDENTITY="LOCAL_SIGNING_IDENTITY" bash macos/build.sh
ditto -c -k --keepParent macos/.build/RMux.app macos/.build/RMux.zip
```

将占位符替换为本机签名身份名称或指纹，仅通过本地环境变量传入。脚本会分别为内置 CLI 和应用签名，启用 Hardened Runtime、请求安全时间戳并验证签名。证书、私钥、签名身份、Team ID 及公证凭证均无需写入仓库。

Developer ID 签名和 Apple 公证是两个步骤；此构建命令不会提交公证。GitHub Actions 未配置签名身份时仍生成 ad hoc 开发包。

### 发布 GitHub Release

先在 `CHANGELOG.md` 的 **Unreleased** 下补充更新内容并提交源代码修改，然后运行：

```sh
bash macos/release.sh 0.1.2 --publish
```

脚本会更新应用和 CLI 版本、整理 changelog、在独立目录构建，使用本地 Developer ID Application 证书签名，通过钥匙串中的 `RMux` 凭证配置完成 Apple 公证，并验证解压后的安装包。加上 `--publish` 后，会提交版本信息、将当前分支和版本标签推送到 `origin`，并上传 `RMux.zip` 与 `SHA256SUMS`，使用 changelog 作为发布说明。需要先登录 GitHub CLI。

不加 `--publish` 时只准备本地安装包，不会 commit、push 或发布。检查并提交生成的版本与 changelog 修改后，可重新加上 `--publish` 执行。可通过 `RMUX_NOTARY_PROFILE` 指定其他钥匙串配置；安装了多个签名身份时，通过 `RMUX_SIGN_IDENTITY` 选择。上述值只放在本地环境变量中。

如果更新版本后执行失败，检查并提交已生成的版本信息，再使用相同版本号重试即可。脚本会报告失败阶段和日志目录。构建会忽略全局 `CFLAGS`、`CPPFLAGS`、`CXXFLAGS`、`LDFLAGS`，并指定 macOS 14 为最低部署版本；发布时会验证两个内置可执行文件的最低系统版本。

### GUI 工作区

1. 点击 **Add a Host** 或侧栏 **+**，填写显示名称并选择 **Connection**：
   - **SSH**：填写 OpenSSH 主机别名或 `user@host`。需要指定私钥时，在 **Identity file** 输入路径或点击 **Choose…** 选择 `.pem` 等文件；不指定则沿用 OpenSSH 配置。
   - **AWS SSM**：填写实例 ID（`i-…` 或 `mi-…`）、AWS Region 和 AWS profile；Region 和 profile 留空时沿用 AWS SDK 默认配置。凭证及权限见下方“SSM 连接”。

   主机列表、连接设置及上次选择会保存在本机；私钥内容和 AWS 凭证不会复制到应用。已有版本的主机设置会自动迁移为 SSH。右键主机可编辑或移除。
2. 侧栏以 **Hosts / Files / Port Forwarding** 为主入口。选择一个 Host，展开其 **Terminal / Tmux Sessions**，主内容区显示该主机概览。双击当前 Host 可收起或再次展开，也可点击右侧箭头；允许全部收起，连接和会话结果保留。选择主机只是切换上下文，不会自动连接。点击 **Connect** 验证 SSH / SSM 连接，成功后 **Find Sessions** 和会话刷新按钮启用；未连接、正在连接或连接失败时显示灰色。无需先打开终端，打开 Terminal 也会启动主机验证。状态每 15 秒验证一次，关闭最后一个终端不会禁用该主机的会话查询；连接失败时禁用查询并清除过期结果。右键 **Disconnect** 停止主机验证，已有终端、文件任务和端口转发独立运行。
3. **Tmux Sessions** 属于该 Host 的远端用户和 tmux socket。SSH 与 SSM 即使指向同一服务器，也可能使用不同用户，看到不同会话。点击 **Tmux Sessions** 标题可收折整个区域；各主机在本次应用运行期间分别保留折叠状态、会话结果和筛选条件，刷新不会自动展开。列表每个会话仅显示一行，展示名称、当前目录及 Claude / Codex / Node 等命令图标，按会话名、窗口名、命令或路径筛选。点击会话预览其活动 pane 的最近 80 行输出、工作目录及 PID；多 pane 会话可通过 **…** 菜单选择其他 pane，右键菜单也提供预览操作。预览和终端共用主内容区，打开任意内容会替换主机概览。点击预览中的 **Open Session** 或会话旁的 attach 图标接回会话。预览可点 **×** 或按 `⌘W` 关闭；选择终端标签页会切回终端，同时选中其对应的已保存主机，已有连接保持运行。命令图标根据前台命令和窗口名推断，仅用于展示。
4. **Terminal** 打开对应 Host 的 SSH 或 SSM 终端标签页，标签页、关闭按钮和新建按钮与应用标题位于同一顶部栏。标签较多或窗口较窄时支持横向滚动。使用工具栏分屏按钮可左右或上下分屏，每个标签页最多四个终端，分隔线支持拖动调整。新分屏沿用该标签页的主机及连接方式，即使侧栏已经切换到其他主机。
5. 点击独立的 **Files** 入口打开双栏文件管理器：左侧立即浏览本机，右侧 **Select Host** 可搜索已保存的主机。选中后独立连接，SSH 主机自动使用 SFTP，SSM 主机使用原生 SSM 文件传输，无需先打开 Terminal 或点击 Host 的 Connect。点击远端顶部带下拉箭头的主机名称可重新选择；本地目录保持不变，每个主机在本次应用运行期间保留自己的目录与浏览状态。主机概览或右键菜单的 **Open in Files** 可直接定位到该主机。侧栏选择及终端切换不会更改 Files 已选的主机。

   支持路径面包屑及地址输入、前进/后退/上级、排序、筛选、隐藏文件、多选上传下载、拖入本地文件上传、新建目录、重命名、删除文件及空目录。底部统一队列显示所有主机的上传/下载、速度、字节进度、校验状态，并支持取消和重试；已有文件先确认覆盖，传输完成并校验后再替换。任务在创建时绑定主机配置及路径，切换或编辑主机后仍使用原目标，重试也使用原配置。文件视图替换主内容区，终端连接继续保留。关闭 Files 后任务继续运行，再次打开可返回浏览器和队列；退出应用后传输停止。
6. 点击侧栏 **Port Forwarding**，可在未连接时提前创建 SSH 或 SSM 转发规则：从已保存的 Hosts 中选择主机，指定本地端口、远程目标地址和端口。保存后点击 **Start**，转发自行建立所需连接，无需主机先 Connect 或已有终端。规则卡片显示监听状态、活跃连接数及错误；可停止、编辑、删除、复制地址或在浏览器打开。切换 Host、关闭终端或关闭管理页仍继续转发，退出应用会停止转发并等待连接清理，重启后规则保留但不会自动启动。

主机配置支持默认 tmux socket、socket 名称（`-L`）和 socket 路径（`-S`），会话查询、预览和 attach 会使用同一份配置。关闭终端会断开对应客户端，tmux 会话仍在远端运行。打开的终端不会随主机配置删除而关闭；重启应用后需重新打开终端。

终端命令退出后会保留输出，方便查看连接错误。按任意键或使用 `⌘W` 关闭该 pane。

终端选区与复制使用 Ghostty 原生行为：拖动选中文字、双击选词、三击选行，松开鼠标后自动复制到 macOS 剪贴板。也可以使用 `⌘C` 复制当前选区、`⌘V` 粘贴。tmux、Vim 等应用接管鼠标时，可按住 `⇧` 进行终端文字选择。

tmux 的 **Copy / Copy and send to terminal** 可通过 OSC 52 将选区写入 macOS 剪贴板。终端中的程序可以写入剪贴板，读取剪贴板的请求会被拒绝。tmux 需要启用向外层终端发送复制内容（`set-clipboard` 为 `on` 或 `external`，且外层终端支持 `Ms` 能力）。

按住 `⌘` 点击 HTTP / HTTPS 链接，可使用系统默认浏览器打开。按住 Command 悬停时显示手形光标和链接地址提示。支持普通 URL、Markdown 中的 URL、自动换行的长 URL 和 OSC 8 超链接，在 tmux 等接管鼠标的应用内也可使用。

| 快捷键 | 操作 |
| --- | --- |
| `⌘T` | 为侧栏选中的主机新建终端标签页 |
| `⌘D` / `⇧⌘D` | 当前标签页左右 / 上下分屏 |
| `⌘W` | 关闭当前转发管理页、文件视图、预览或终端 pane |
| `⇧⌘F` | 打开独立 Files 文件管理器，在页面中选择远端主机 |
| `⇧⌘P` | 打开端口转发管理页 |
| `⇧⌘]` / `⇧⌘[` | 下一个 / 上一个标签页 |
| `⌘R` | 刷新侧栏选中主机的 tmux 会话 |

Host 的 **Connected** 表示最近一次连接验证成功，不代表有终端标签页或永久连接；Terminal、Files 和转发各自管理所需连接。SSH 会话发现和预览使用无交互连接。如果看到首次连接的主机校验或身份验证失败，先通过 **Terminal** 建立 SSH 连接并根据 OpenSSH 的提示操作，再点击主机 **Retry**，成功后重试 **Find Sessions**。查询需要可无交互使用的密钥或 SSH agent。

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
target/release/rmux --host ubuntu@host --identity-file ~/keys/dev.pem tree
```

从 `tree` 里选取实际的 pane ID 和会话名。`attach` 也接受形如 `'$0'` 的 session ID。用 tmux 的 detach 快捷键（默认 `Ctrl-b` 后按 `d`）退出客户端，远端进程会继续运行。

目标会话使用自定义 socket 时，在子命令前加 `--socket-name NAME` 或 `--socket-path PATH`。`tree --json` 会输出会话、窗口和 pane，包括前台命令、工作目录、pane 启动进程的 PID 和当前选中状态。

## SSM 连接

支持原生 AWS Systems Manager Session Manager，无需 SSH 端口或私钥。终端、分屏、tmux 会话发现、pane 预览、attach、文件管理和 TCP 端口转发均可通过 SSM 使用。当前支持远端 Linux / macOS。

SSM 连接由内置的 **Rust AWS SDK + TLS WebSocket 数据通道**实现，**无需安装 AWS CLI 或 Session Manager plugin**。RMux 使用官方 SDK 的凭证链，支持环境变量、`~/.aws/config` / `~/.aws/credentials`、角色配置、`credential_process` 及已有的 IAM Identity Center（SSO）登录缓存。应用只保存 profile 名称，不保存 AWS 密钥或会话令牌。

如果使用 SSO，需先通过组织的登录工具建立有效登录缓存，例如 `aws sso login --profile NAME`；RMux 当前不包含初次 SSO 浏览器登录界面。AWS CLI 只是可选的登录工具，不参与 RMux 的终端连接。

目标必须是处于在线状态的 SSM 托管节点，安装 SSM Agent 并具备所需实例权限和服务网络连接。调用者需要 `ssm:StartSession`（包括 `AWS-StartInteractiveCommand` 文档）、`ssmmessages:OpenDataChannel` 和自己会话的 `ssm:TerminateSession` 权限。启用 Session Manager KMS 加密时，还需相应密钥的 `kms:GenerateDataKey` 权限。RMux 不会创建或修改 IAM 权限。

将示例 ID、Region 和 profile 换成自己的配置：

```sh
target/release/rmux --ssm-target i-0123456789abcdef0 --region us-west-2 --profile dev shell
target/release/rmux --ssm-target i-0123456789abcdef0 --region us-west-2 --profile dev tree --json
target/release/rmux --ssm-target i-0123456789abcdef0 --region us-west-2 --profile dev preview %57
target/release/rmux --ssm-target i-0123456789abcdef0 --region us-west-2 --profile dev attach rmux
```

SSM 的 OS 用户由 Session Manager **Run As** 设置决定，通常为 `ssm-user`。要接回 SSH 用户创建的 tmux，会话需要以相同用户运行，并使用相同 socket；仅填写 socket 路径不会绕过文件权限。RMux 不会自动切换用户或提权。可同样配置 `--socket-name` / `--socket-path`。

会话发现和预览每次启动一个短暂的 SSM 会话，数据通道查询限时 30 秒，需要远端的 `sh`、`base64` 和 `mktemp`。凭证加载、API 请求及连接分别有独立超时。查询保留远端命令的原始输出和退出状态；连接失败或输出不完整时显示错误。

关闭、取消、超时或协议错误后，RMux 关闭数据通道并尝试终止它创建的 SSM 会话。连接中断会显示错误，不会自动把输入重放到新会话。实现细节、测试范围及参考来源见 [原生 SSM 实现](docs/ssm.md)。

## 文件管理与传输

SSH 连接直接使用 OpenSSH 的 `sftp` 子系统，支持仅允许 SFTP 的服务端；不依赖远端 shell、Python 或 CLI 文本解析。首次 SSH 登录需要先接受主机密钥并设置密钥或 agent 认证，图形文件操作使用 BatchMode，不弹出终端密码提示。

SSM 连接使用相同的 Rust SFTP v3 文件客户端，经原生 Session Manager 数据通道传输。远端需要 **Python 3** 和 **openssh-sftp-server**；应用在内存中运行一个标准库编码桥接脚本，保护二进制数据不受 PTY 字节处理影响，不安装远端文件、不监听端口、不使用 SSH 密钥或 SSH 服务端连接。默认目录为 Session Manager OS 用户的主目录，权限沿用该用户。

```sh
rmux --host devbox files list /home/ubuntu
rmux --host devbox files upload ./video.mp4 /home/ubuntu/video.mp4
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 files list
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 files download /home/ssm-user/video.mp4 ./video.mp4
# 明确允许原子替换已存在的目标文件
rmux --host devbox files upload --overwrite ./video.mp4 /home/ubuntu/video.mp4
```

文件按 32 KiB 分块、最多 16 个请求并行在途，内存有界，不受 tmux 查询的 64 MiB 输出限制；进度以 JSON Lines 输出。上传完成后读取远端临时文件计算 SHA-256（增加一次回读流量）；下载同时计算接收内容摘要并重新读取本地临时文件核对摘要，另核对远端大小与修改时间。临时文件使用私有权限，验证完成后原子改名；服务器支持 `posix-rename@openssh.com` 时才能原子覆盖。

当前传输范围为普通文件，支持目录浏览和管理，尚不递归传输目录或跟随符号链接；文件名必须为 UTF-8。临时文件以 `0600` 创建，校验后保留源文件的普通读写执行权限及修改时间，不复制 setuid/setgid、所有者、ACL 或扩展属性。取消或断网时不会把部分文件作为最终目标，普通错误会尝试清理临时文件；连接中断或进程被终止时可能留下 `.rmux-*.part`，开启隐藏文件后可清理。重试从头传输，队列仅保留在当前应用进程中。

应用图标的矢量绘制源为 `macos/Tools/GenerateIcon.swift`，生成资源位于 `macos/Assets/`；`Info.plist` 与构建脚本已包含多分辨率 `.icns`，用于 Dock、Finder 和应用切换器。

## 端口转发

将远端服务映射到本机 **127.0.0.1**，仅本机可连接。支持 TCP、本地端口选择和远程目标地址；不包含反向转发、SOCKS 或 UDP。

```sh
# 本机 http://127.0.0.1:8080 → SSH 主机的 127.0.0.1:3000
rmux --host devbox forward --local-port 8080 --remote-port 3000
# 本机 8765 → SSM 实例上的 8765，无需 SSH 或 Session Manager plugin
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 forward --local-port 8765 --remote-port 8765
# 目标地址从远程主机解析和连接
rmux --ssm-target i-0123456789abcdef0 --region us-west-2 forward --local-port 15432 --remote-host db.internal --remote-port 5432
```

CLI 保持前台运行，输出 JSON Lines 状态，按 `Ctrl-C` 停止。启动后先监听本机，远程连接在本地应用接入时建立，因此 **Listening** 表示本机端口已就绪，不表示远程目标一定可达；远程认证、权限及目标端口错误会显示在卡片中。每条规则最多同时处理 16 个 TCP 连接，本地端口占用会明确报错，不会抢占其他进程的监听。

SSH 使用 OpenSSH `-W` 的 TCP 通道，沿用密钥、跳板机和主机校验；转发使用无交互认证，首次主机校验应先打开 SSH 终端完成。SSM 使用 `AWS-StartPortForwardingSession` 或 `AWS-StartPortForwardingSessionToRemoteHost` 和 Rust 实现的 smux v1 二进制流，不需要远端 Python、SFTP 或 SSH 服务。调用者需要相应文档的 `ssm:StartSession`、数据通道及终止自己会话的权限。原生转发要求 SSM Agent 3.1.1374.0 或更新版本。

每个本地 TCP 连接使用独立 SSH 通道或 SSM 会话；SSM 会话按需创建，会占用对应的 AWS 会话配额。停止后关闭监听及现有连接，并对创建的 SSM 会话执行有界清理。断开的 TCP 流不会重连或重放，新连接可重新尝试。转发规则保存在本机，包含目标地址和主机引用，不保存凭证。

## 开发

```sh
cargo fmt --all --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
bash macos/test.sh  # macOS GUI 主机、tmux 折叠、图标、分屏、Files 与转发状态检查
macos/.build/RMux.app/Contents/MacOS/RMuxApp --selection-copy-check  # 原生剪贴板检查，需先构建应用
macos/.build/RMux.app/Contents/MacOS/RMuxApp --link-open-check       # 原生链接检查，不会实际打开浏览器
```

后续开发方向包括 RMux 启动的 Agent 的结构化事件和通知。

## 许可与致谢

RMux 使用 [MIT 许可证](LICENSE)。内嵌 Ghostty 及其他依赖的许可和参考来源见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)；原生 SSM 协议实现说明见 [docs/ssm.md](docs/ssm.md)。
