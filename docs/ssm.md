# 原生 Rust SSM

RMux 的 SSM 连接包含在 Rust `rmux` 可执行文件中。Swift GUI 只传入实例 ID、Region、profile 和终端操作，凭证及数据通道由 Rust 进程处理。

## 连接流程

1. 官方 AWS SDK 从配置及默认凭证链加载凭证，调用 `StartSession`。
2. 校验返回的数据通道地址、Region 和 session ID，通过 TLS WebSocket 建立连接。
3. 完成 Session Manager 二进制协议握手；若要求 KMS 加密，通过官方 KMS SDK 生成数据密钥，由 AWS-LC 执行 AES-256-GCM 加解密和挑战响应。
4. 按序处理终端输出，对输入和输出进行 ACK；重传使用原消息 ID、密文和序号，重复输出只显示一次。输入、乱序缓存和查询输出均有上限。
5. 交互终端进入 raw mode，传递按键及窗口尺寸；退出时恢复本机终端设置。
6. 关闭、取消、失败及超时均汇入有时限的 `TerminateSession` 清理流程。已消失的会话视为清理完成，仅处理当前进程创建的会话。

终端连接使用标准 shell；tmux attach 和查询通过 `AWS-StartInteractiveCommand` 执行。查询使用带唯一标记的 base64 结果帧，避免远端 PTY 的换行处理破坏 tmux 输出，同时保留 stderr 和退出码。

## 凭证与边界

- 使用官方 AWS SDK 的 profile、环境变量、共享配置、角色及 SSO 缓存支持。初次 SSO 登录需由现有登录工具完成。
- GUI 不接收密钥或数据通道令牌；不把令牌放入命令行、日志或配置文件。
- TLS 证书验证保持启用。SSM 数据通道限制为当前 Region 的 AWS 标准、FIPS 或 VPC endpoint 地址。
- 使用独立 Rust 进程运行每个终端和查询；关闭一个终端不会终止其他连接。远端 OS 用户仍由 Session Manager Run As 设置决定。
- 当前范围为 Linux / macOS shell、tmux、分屏、预览、文件管理和本地 TCP 端口转发；不包含 RDP 客户端或自动重连。
- 正常退出、信号取消及错误会尝试服务端清理；强制杀死进程、系统崩溃或网络不可用时无法保证即时终止，剩余会话由 Session Manager 的超时策略管理。

## 参考项目

- [SolardiaX/ssm-tunnel](https://github.com/SolardiaX/ssm-tunnel)：参考其将 Session Manager 实现内置到应用、凭证复用、独立会话进程及幂等清理的设计。该项目使用 Go；RMux 的连接及本地 TCP 转发使用 Rust，不包含 Go worker 或外部 plugin。EC2 Instance Connect 和 RDP 客户端不属于当前范围。
- [AWS Session Manager plugin](https://github.com/aws/session-manager-plugin)：用于核对二进制封包、UUID 字节顺序、ACK 标记、握手及 KMS 加密协议。RMux 以 Rust 实现协议，保留兼容的协议版本字段；该字段不表示调用了 plugin。

来源及许可说明见 [THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md)。

## 验证

`cargo test --locked` 覆盖二进制帧与损坏输入、模拟 WebSocket 握手、ACK 身份、乱序及重复消息、加密挑战、密文篡改、PTY raw mode 恢复、查询输出编码及已终止会话的幂等清理。测试不需要 AWS 凭证。

2026-12-16 已在 `us-west-2` 的真实 Linux 托管节点上验证原生 shell 输入、95 秒空闲保活、tmux 会话查询、Unicode pane 预览及 attach/detach。测试使用独立临时 tmux socket，登录用户为 `ssm-user`，tmux 版本为 3.4。

真实联调中，远端命令结束后 AWS 已将会话置为 `Terminated`，再次调用 `TerminateSession` 会返回 `ValidationException: Session is not in a valid state`。RMux 将这一明确响应视为清理完成，其他校验错误或权限错误仍会报告。

### 文件管理

`files` 命令通过 `AWS-StartInteractiveCommand` 启动远端 `sftp-server`，使用同一套 Rust SFTP v3 客户端处理 SSH 和 SSM 文件操作。SSM Agent 的终端路径不能假设为二进制透明，因此使用在内存中执行的 Python 3 标准库桥接脚本，按有界 base64 行传递文件协议数据。桥接脚本不写入远端磁盘，不开放监听端口。远端需安装 Python 3 和 openssh-sftp-server；本机数据通道、凭证、SFTP 客户端、传输及校验均由 Rust 实现，仍不需要 AWS CLI 或 Session Manager plugin。

文件流使用独立的有界双向流，与终端渲染和查询输出分开；发送前等待远端桥接就绪标记。会话 reason 为 `rmux files`；SIGTERM、SIGINT、SIGHUP 仍进入当前会话的终止清理，不影响其他会话。每个协议响应限时 30 秒，文件整体没有 30 秒或 64 MiB 限制。

2026-12-16 已在用户指定的真实 SSM 节点和 SSH 主机验证 2 MiB 任意二进制文件的上传下载、中文/引号文件名、目录浏览、新建目录、重命名、覆盖拒绝及明确覆盖、SHA-256 校验，测试文件和目录已清理。两种连接均验证了取消进行中的上传不会发布不完整的目标文件。目录递归传输和断点续传尚未实现，详细边界见 README。普通权限和修改时间保留由本地真实 sftp-server 往返测试覆盖。

同日通过真实 SSM 完成 65 MiB 二进制文件上传、下载及完整 SHA-256 往返比对，验证超过原查询 64 MiB 上限的文件可正常传输。该次测试上传（含远端回读校验）约 257 秒，下载（含本地回读校验）约 181 秒；这是当次网络环境下的记录，不作为吞吐保证。远端测试文件已删除。

其他环境仍需配置有效的实例 ID、Region 和凭证。上述联调不能替代特定环境的 IAM、KMS 策略或 SSO 登录验证；KMS 加密挑战和密文验证目前由自动化测试覆盖。

### 本地 TCP 转发

`forward` 仅绑定 `127.0.0.1`。本地客户端接入后创建 `rmux forward` 会话，使用官方 `AWS-StartPortForwardingSession` 文档；指定其他目标地址时使用 `AWS-StartPortForwardingSessionToRemoteHost`。握手仅接受 `Port` 类型，数据走原生二进制通道；在 Rust 内实现 smux v1 的 SYN / PSH / FIN / NOP，不经过 shell 或 PTY，也不需要 Python、SFTP 服务或 Session Manager plugin。

每个 TCP 连接有独立会话和有界流缓冲，每条规则最多 16 个连接。停止转发时先关闭本地监听，再广播取消并等待每个会话的 `TerminateSession` 清理。关闭管理页不停止规则，退出应用则等待清理；启动时不会恢复监听。远程目标的名称在托管节点上解析，访问权限沿用 AWS IAM 和节点网络策略。

2026-12-16 在指定实例上验证 SSH、SSM 本机目标文档和 SSM 远程主机文档：各 3 个并发 HTTP 连接，每个连接在同一 TCP 流中执行 GET 和 256 KiB 任意二进制 POST / 回传，并测试存在活跃连接时停止。监听经 `lsof` 确认为 `127.0.0.1`，停止后端口释放，AWS 查询无残留 `rmux forward` 会话。另验证了端口冲突、非法端口和目标地址拒绝，以及未连接远端时停止。首轮远程主机文档测试出现过一次 ACK 超时，错误被报告且会话已清理；随后两轮并发复测通过。这不提供网络无中断或自动恢复保证。
