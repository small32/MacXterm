# MacXterm 交接文档

> 本文档供接手后续工程的 Agent/开发者使用。读完本文即可继续开发，无需其他背景。
> 后续功能清单与逐阶段完成步骤见 `ROADMAP.md`。

## 1. 项目概述

**MacXterm**：MobaXterm 风格的 macOS 原生终端应用，Swift + AppKit（界面待定），个人研究用独立实现，不基于 MobaXterm 代码。

- 仓库：`https://github.com/small32/MacXterm`（公开，默认分支 `main`）
- 当前提交：`980a62f`（改名提交）；上一提交 `f7ebee2`（功能内核）
- 历史已清理：仅 2 个提交，无 Windows/Rust/Tauri 旧代码残留

### 开发方向（重要）

- **只做 Swift/macOS**。Windows 版、Tauri/React 版、Rust 内核已全部废弃删除，不要恢复。
- **先写功能代码，界面晚点做**：界面由用户在 macOS 上自行完成，Agent 负责无 UI 的功能层（连接、协议、传输、数据）。
- 功能目标：一比一复刻 MobaXterm 的核心体验（会话管理、SSH/SFTP、终端、分屏、多标签等）。协议栈工作量大，**不要谎称完成**；未接入的部分要如实标注。

## 2. 当前代码结构

```
Package.swift               SwiftPM 包（macOS 13+，可执行目标 MacXterm + 测试目标 MacXtermTests）
Sources/MacXterm/
  main.swift                CLI 入口（about / decode / import / export / list）
  Core/
    Session.swift           会话模型：SessionPath（层级路径主键）、Session（含 lastUsed/sortOrder）、ConnectionParams、SessionKind
    BookmarkCodec.swift     格式 A/B/C 编解码 + BookmarkTemplate（实测骨架模板）
    IniDocument.swift       字节保真 INI：逐字节切行、GBK 保真、BOM/CRLF 保留、按节替换
    SessionStore.swift      TSV 存储：逐行容错、options 转义、lastUsed/sortOrder、touch/recent、排序与分组
    SessionService.swift    业务服务：INI 导入、导出（模板保真）、会话树、凭据衔接（setPassword/sshConfig/removeSession）
    Credentials/
      CredentialStore.swift 凭据存储协议 + KeychainCredentialStore（钥匙串）+ MemoryCredentialStore
    Connection/
      ConnectionStateMachine.swift 连接状态机 + ConnectionRetryPolicy（指数退避）+ ConnectionManager（重连执行器）
    PtySession.swift        macOS 原生 PTY：forkpty + exec，GCD 读源，TERM 设置，NSPasteboard 剪贴板读写
    TermScreen.swift        VT/ANSI 屏幕模型：光标/清屏/SGR 16/256/真彩色、scrollback、备用屏、滚动区域、鼠标模式与编码、OSC 52
    SftpClient.swift        SFTP 协议抽象 + LocalSftpClient（本地浏览，可用）+ RemoteSftpClient（经 SSH 的 SFTP v3 实现）
    SFTP/
      SFTPProtocol.swift    SFTP v3 帧/包/属性编解码与常量
      SFTPClientHandler.swift SSH 子通道上的 SFTP 帧收发与请求响应匹配
    SSH/
      SSHConfig.swift       SSH 配置模型：host/port/user/认证方式，与 ConnectionParams 衔接
      SSHConnection.swift   连接管理：NIO 握手、主机密钥校验、超时、会话子通道
      SSHSession.swift      SSH shell 会话：PTY+shell 请求、写输入、输出/退出回调、resize
      OpenSSHKey.swift      OpenSSH 私钥文件解析（Ed25519 / ECDSA P-256/384/521）
  Resources/Assets/         sprite 资源（11 张 png，已脱敏），供界面复刻用
Tests/MacXtermTests/        12 个测试文件：codec / INI / store / service / 终端 / SSH 配置 / 私钥解析 / SFTP 协议与本地客户端 / 凭据 / 连接状态机与重连
pixel-spec.md               像素级界面规格（从截图实测反推，含 macOS 适配章节）
```

## 3. 数据格式研究结论（核心资产）

### 格式 B（Bookmark）— 最重要

```
#<类型码>#<子码>%f1%f2%...#字体#标志#备注#尾
```

- `f[1]` host、`f[2]` port、`f[3]` user、`f[9]` 次级端口、`f[14]` SSH 私钥路径（支持 `_CurrentDrive_:` 宏）、`f[19]` 代理类型、`f[20]` 代理主机、`f[21]` 代理端口（默认 1080）
- **未知字段必须原样保留，不猜语义**（BookmarkRecord 已按此设计）
- 类型码：`109`=SSH（子码 0，27/35 字段两种布局）、`91`=RDP（子码 4，32 字段）、`128`=VNC（子码 5，15 字段）、`105`=WSL（子码 14，仅发行版名）
- **导出保真**：导入时保存整条原始串（`options["moba.bookmark"]`），导出时按原布局重建，只覆盖 host/port/user；手建会话才用模板骨架
- 之前 Rust 版已验证：真实 INI 导入 39 条 → 导出 39 条逐字节一致（该验证已随 Rust 版删除，MacXterm 的等价测试在 `SessionServiceTests.testImportExportRoundtrip`）

### 格式 A（SessionsList）

```
ssh:user@host|ssh:admin@host2|
```
`|` 分隔，无端口。无端口时用模板默认端口。

### 格式 C（逻辑路径）

```
User sessions\Project\Session
```
层级路径，支持 `\` 和 `/`，规范化为 `\`；会话主键是路径而非连接属性。

### INI 要求（必须遵守）

- **逐字节切行**：GBK 双字节的第二字节可能是 0x0A/0x0D，不能先整体解码再切行（`IniDocument.parse` 已按字节实现）
- Latin-1/GBK 字节保真映射；保留 BOM 与 CRLF
- 按节解析 `[Bookmarks]`；导出只替换 `[Bookmarks]`，保留 `SubRep`、`ImgNum` 和其他所有节

## 4. 已完成功能

- 会话模型（SessionPath 主键、kind、conn、group、options 保留区）
- 格式 A/B/C 编解码 + 4 种协议模板（SSH/RDP/VNC/WSL）
- 字节保真 INI 解析/编码 + 节替换
- TSV 存储（容错加载、转义、BOM）
- 导入/导出服务（模板保真、会话树去重）
- PTY 会话（openpty/fork/exec/resize/terminate）
- VT 终端屏幕模型（基础 ANSI/SGR）
- SFTP 抽象 + 本地浏览实现
- CLI 入口 + 5 组测试（**未编译验证**，见下）

## 5. 未完成 / 已知问题（接手后优先处理）

1. ~~编译未验证~~ **已完成**（P0）：`swift build` 零错误零源码警告，23 个断言全部通过。修复要点：`PtySession` 改用 `forkpty` 并把 `waitpid` 移到独立线程（原来占用读源队列导致死锁）；`BookmarkRecord` 分组切分修正（字段串是 `parts[2]`）；`TermScreen` 补 `Cell(ch:fg:bg:)` 构造；`IniDocument` 的 `UnicodeScalar(0xFFFD)` 类型推断；`SessionService` 记录导入源 INI 用于无模板导出保真。测试环境说明：本机只有 Command Line Tools、没有 XCTest，`swift test` 无法编译测试目标；用临时 XCTest 兼容层跑完了全部断言（未提交到仓库）。
2. **SFTP 远程传输层（P2）已完成**：`RemoteSftpClient` 在 P1 的 SSH 连接上打开 `sftp` 子系统并实现 SFTP v3 协议（`Sources/MacXterm/Core/SFTP/`），`listDirectory`/`download`/`upload`/`createDirectory`/`remove`/`rename` 全部可用，32KB 分块 + 进度回调。支持 `init(config:)`（自建 SSH 连接）和 `init(connection:)`（复用已有连接）。已用真实 `sftp-server` 端到端验证。**尚未支持**：断点续传、传输取消/超时重试、符号链接语义、posix-rename 扩展。
3. **终端交互（P3）已完成**：`TermScreen` 扩展了 `TermColor`（`.palette(0..255)` / `.rgb`）、scrollback（`scrollback`、`fullText`、`maxScrollback`）、备用屏（1049/1047/1048）、滚动区域（DECSTBM）、IL/DL/ICH/DCH/ECH、DECTCEM 光标可见性、鼠标模式（1000/1002/1003/1006/1015）解析与 `encodeMouseEvent` 编码、OSC 52 剪贴板回调；修复 CRLF 被 Swift 当作单个 Character 导致换行失效的潜伏 bug。`PtySession` 设 TERM=xterm-256color/COLORTERM=truecolor，resize 发 SIGWINCH（实测 zsh trap 收到），新增静态/实例的 `clipboardText()`/`setClipboardText`/`copyToClipboard`（NSPasteboard）。真实 shell 验证过 ls -G 彩色、vim 备用屏与写文件、top 进程表、resize 前后 stty size 正确。**未覆盖**：宽字符/组合 emoji（按 Character 存 Cell）、鼠标悬停语义、剪贴板仅纯文本、`feed(Data)` 跨块 UTF-8 拆分未做流式解码。
4. **PTY 已在本地验证**：已用真实 zsh 验证过启动、输出、resize、退出回收；仍需在 UI 集成场景复测。
5. **SSH 连接层（P1）已完成基础可用**：`SSHConnection`（握手/认证/超时/关闭）+ `SSHSession`（PTY + shell、写入、输出/退出回调、resize）+ `OpenSSHKey`（Ed25519、ECDSA P-256/384/521 私钥解析）。已用临时本地 sshd 做过端到端验证：私钥认证、打开 shell、写命令读回显、`stty size` 确认 PTY 尺寸、`exit` 退出码 0、错误主机密钥 pin 被拒、缺失私钥/端口不可达均正确报错不崩溃。**尚未支持**：密码认证未实测（仅代码路径）、加密私钥（bcrypt）不支持、RSA 私钥不支持、ssh-agent 不支持、`SSHConnection.globalRequestDelegate`/端口转发未接。
6. **会话管理与凭据（P4）已完成**：`KeychainCredentialStore`（Security 框架 generic password，测试用唯一 service 清理）与 `MemoryCredentialStore`；`SessionService` 的 `setPassword`/`password`/`setKeyPassphrase`/`keyPassphrase`/`setPrivateKeyPath`/`sshConfig(forSession:credentials:)`/`removeSession`。`ConnectionStateMachine`+`ConnectionRetryPolicy`+`ConnectionManager` 已测试退避、最多重试次数、连接丢失重连、retryNow、stop 取消。`SessionStore.touch/recent/sortedSessions/grouped`，CLI `recent`/`touch`/`credential`（秘密经 stdin，不打印；`MACXTERM_HOME` 可隔离目录）。**未覆盖**：真实 SSH 连接上的自动重连集成（Manager 提供回调式 connect 闭包，UI 需把 SSHConnection.connect 传进去并调用 connectionLost）；sudo/SSH agent 凭据。
7. **界面未开始**（用户安排，Agent 不做）。

> 后续功能层（2026-12-26）：P5 标签/分屏和多重执行、P7 宏/ZModem/串口已实现并验证。系统 SSH 的三类转发（本地、远程、动态 SOCKS）均通过隔离回环 sshd 的真实字节往返，错误主机密钥被拒绝，停止后监听关闭，未修改用户 SSH 配置。物理串口枚举只看到调试控制台、蓝牙和不能确认外接适配器的节点，未打开未知设备，物理 TX–RX 用例默认跳过；伪终端 20 轮收发及 termios 恢复通过。ZModem 另经隔离 sshd 实测 256 KiB 上传、下载和同名保护通过（临时驱动）。VNC 为原生 TLS-first + 服务器证书验证 + VNC 口令认证（系统信任或指定根）；独立复验通过 TLS 1.2 握手、口令认证（与独立 DES oracle 一致）、ServerInit、2×2 首帧像素与键鼠消息，不受信证书、错误钉扎、主机名不符、TLS 1.1、明文 TCP 和仅 None 服务器均被拒绝且不读取口令；未对接真实 VNC 桌面。复验期间修复了三处回归：认证响应写出顺序、None 后多余字节、DES 密钥参数误传指针。RDP 使用独立 FreeRDP 3 进程及钥匙串密码，参数 `/sec:nla`、`/cert:deny`、`/from-stdin:force` 已按上游源码核对；临时解包的 FreeRDP 3.35.0 完成回环连接尝试、传输失败报告与主动停止验证（未完成真实 NLA 认证，不能称为认证失败退出），未验证真实 RDP 登录或桌面显示；`/cert:deny` 首次连接未登记服务器会被拒绝。界面及 UI 集成仍由用户负责；测试的硬件和网络验收不伪装为完成。

## 6. 功能补齐优先级（与用户确认过）

| 优先级 | 功能 | 状态 |
|---|---|---|
| P0 | macOS 编译验证 + 修错 | **已完成**（本地提交 `04c01c0`） |
| P1 | SSH 连接层（SwiftNIO SSH） | **已完成基础能力**（本地提交 `af2fd56`），遗留见第 5 节 |
| P2 | SFTP 远程传输（接 P1 的 SSH 子系统） | **已完成**（本地提交），遗留见第 5 节 |
| P3 | 终端交互完善（真彩色、鼠标、剪贴板、resize 同步） | **已完成**（本地提交），遗留见第 5 节 |
| P4 | 会话管理（连接状态、重连、钥匙串凭据、分组排序） | **已完成**（本地提交），遗留见第 5 节 |
| P5 | 多标签/分屏（多 PTY 实例） | 已实现，主线程调用 TabManager，按窗格 UUID 路由 |
| P6 | RDP / VNC | VNC TLS-first + VNC 口令在隔离端点通过成功/拒绝复验；RDP 经独立 FreeRDP 3 进程接入，实际回环连接与失败退出已验证，真实桌面待外部环境 |
| P7 | 多重执行、SSH 隧道、串口、ZModem、宏 | 功能接口已实现；三类转发与 ZModem 经隔离 SSH 实测，串口物理回环待确认设备；详见 README 和 ROADMAP |

## 7. 构建与测试（在 macOS 上）

```bash
git clone https://github.com/small32/MacXterm.git
cd MacXterm
swift build
swift test
```

CLI 用法：

```bash
swift run MacXterm about
swift run MacXterm decode '#109#0%10.0.0.1%22%user%...'
swift run MacXterm import /path/to/MobaXterm.ini
swift run MacXterm list
swift run MacXterm export out.ini --template /path/to/MobaXterm.ini
```

## 8. 约束与注意事项

- **中文交流**：思考过程全程用中文，回复用中文。
- **脱敏**：代码/测试/文档/回复中不得出现真实主机名、IP、用户名、私钥路径、密文。样例一律用 `10.0.0.1`、`user`、`root` 等。
- **不破解密码**：不处理 MobaXterm 的 `[Passwords]`/`[Sesspass]`/`[SSH_Hostkeys]` 解密，只研究结构。
- **不伪造完成度**：协议栈没接完就如实标注；测试没跑就如实说明。
- **界面不做**：用户安排界面由其在 macOS 上完成；Agent 只交付可被 UI 调用的功能接口（delegate/闭包友好，便于后续接 SwiftUI）。
- **资源加载**：sprite 在 `Sources/MacXterm/Resources/Assets/`，SwiftPM 用 `Bundle.module.url(forResource:withExtension:)` 加载。

## 9. 给接手 Agent 的第一条指令

```
1. 在 macOS 上 clone 仓库，swift build && swift test，把编译错误修掉（见第 5 节风险点）
2. 修好后与用户确认 SSH 库选型（SwiftNIO SSH vs libssh2），开始 P1
```
