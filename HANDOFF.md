# MacXterm 交接文档

> 本文档供接手后续工程的 Agent/开发者使用。读完本文即可继续开发，无需其他背景。
> 后续功能清单与逐阶段完成步骤见 `ROADMAP.md`。

## 1. 项目概述

**MacXterm**：MobaXterm 风格的 macOS 原生终端应用，Swift + AppKit（原生主界面已按 `pixel-spec.md` 实现），个人研究用独立实现，不基于 MobaXterm 代码。

- 仓库：`https://github.com/small32/MacXterm`（公开，默认分支 `main`）
- 当前提交：`980a62f`（改名提交）；上一提交 `f7ebee2`（功能内核）
- 历史已清理：仅 2 个提交，无 Windows/Rust/Tauri 旧代码残留

### 开发方向（重要）

- **只做 Swift/macOS**。Windows 版、Tauri/React 版、Rust 内核已全部废弃删除，不要恢复。
- **界面与功能并行**：主界面已按 `ROADMAP.md` / `pixel-spec.md` 在 `Sources/MacXterm/UI/` 实现并接入功能层；继续补齐协议、传输与尚未接入界面的长尾能力。
- 功能目标：一比一复刻 MobaXterm 的核心体验（会话管理、SSH/SFTP、终端、分屏、多标签等）。协议栈工作量大，**不要谎称完成**；未接入的部分要如实标注。

## 2. 当前代码结构

```
Package.swift               SwiftPM 包（macOS 13+，可执行目标 MacXterm + 测试目标 MacXtermTests）
Sources/MacXterm/
  main.swift                无参数进入原生 GUI；子命令 about / decode / import / export / list / recent / touch / credential / rdp 走 CLI
  RDPCertificateAlert.swift  RDP 连接使用的 AppKit 原生证书提示
  UI/                      原生 AppKit 主界面（按 pixel-spec.md）
    MXAppDelegate.swift           App 委托与屏幕顶部菜单
    MXMainWindowController.swift  主窗口布局、工具栏/侧栏与功能层连接
    MXTheme.swift                 深色基准、深浅色 token 与像素度量
    MXAssets.swift                脱敏 sprite 加载
    MXTabStripView.swift          标签栏与快速连接
    MXSessionTreeView.swift       会话树、筛选、单击/双击
    MXHomeView.swift              主页、最近会话与搜索
    MXTerminalView.swift          终端渲染、输入与 resize
    MXTerminalSplitView.swift     分屏布局与窗格路由
    MXSFTPPanelView.swift         侧栏本地/远程 SFTP 面板（LocalSftpClient / RemoteSftpClient）
    MXSSHReconnectController.swift SSH 连接生命周期与 ConnectionManager 自动重连
    MXStatusBarView.swift         状态栏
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
    Desktop/
      RDPNegotiation.swift  RDP X.224 协商 framer（探测前先协商再 TLS）
  Resources/Assets/         sprite 资源（10 张 sprite + 满幅 appicon.png，已脱敏），供界面复刻用
Tests/MacXtermTests/        功能测试（codec / INI / store / service / 终端 / SSH 配置 / 私钥解析 / SFTP / 凭据 / 连接状态机 / RDP 证书等）
scripts/bundle-app.py       将 MacXterm 与 FreeRDP 及其依赖打包成独立 .app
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
3. **终端交互（P3）已完成**：`TermScreen` 扩展了 `TermColor`（`.palette(0..255)` / `.rgb`）、scrollback（`scrollback`、`fullText`、`maxScrollback`）、备用屏（1049/1047/1048）、滚动区域（DECSTBM）、IL/DL/ICH/DCH/ECH、DECTCEM 光标可见性、鼠标模式（1000/1002/1003/1006/1015）解析与 `encodeMouseEvent` 编码、OSC 52 剪贴板回调；修复 CRLF 被 Swift 当作单个 Character 导致换行失效的潜伏 bug。`PtySession` 设 TERM=xterm-256color/COLORTERM=truecolor，resize 发 SIGWINCH（实测 zsh trap 收到），新增静态/实例的 `clipboardText()`/`setClipboardText`/`copyToClipboard`（NSPasteboard）。真实 shell 验证过 ls -G 彩色、vim 备用屏与写文件、top 进程表、resize 前后 stty size 正确。宽字符/组合 emoji 按两列宽字符存储（续格标记 `isWideContinuation`），`feed(Data)` 缓存未完成字节支持跨块流式 UTF-8；宽度判定由生成的 Unicode 16.0.0 `Emoji_Presentation` + `East_Asian_Width` 表给出（`TermWidthTable.swift`，`scripts/generate-width-table.py` 可离线重生成并用 `--check` 校验）。**未覆盖**：鼠标悬停语义、剪贴板仅纯文本。
4. **PTY 已在本地验证**：已用真实 zsh 验证过启动、输出、resize、退出回收；主界面已通过 `TabManager`/`MXTerminalView` 接入，GUI 场景复测尚未记录。
5. **SSH 连接层（P1）已完成基础可用**：`SSHConnection`（握手/认证/超时/关闭）+ `SSHSession`（PTY + shell、写入、输出/退出回调、resize）+ `OpenSSHKey`（Ed25519、ECDSA P-256/384/521 私钥解析）。已用临时本地 sshd 做过端到端验证：私钥认证、打开 shell、写命令读回显、`stty size` 确认 PTY 尺寸、`exit` 退出码 0、错误主机密钥 pin 被拒、缺失私钥/端口不可达均正确报错不崩溃。**尚未支持**：密码认证未实测（仅代码路径）、加密私钥（bcrypt）不支持、RSA 私钥不支持、ssh-agent 不支持、`SSHConnection.globalRequestDelegate`/端口转发未接。
6. **会话管理与凭据（P4）已完成**：`KeychainCredentialStore`（Security 框架 generic password，测试用唯一 service 清理）与 `MemoryCredentialStore`；`SessionService` 的 `setPassword`/`password`/`setKeyPassphrase`/`keyPassphrase`/`setPrivateKeyPath`/`sshConfig(forSession:credentials:)`/`removeSession`。`ConnectionStateMachine`+`ConnectionRetryPolicy`+`ConnectionManager` 已测试退避、最多重试次数、连接丢失重连、retryNow、stop 取消。`SessionStore.touch/recent/sortedSessions/grouped`，CLI `recent`/`touch`/`credential`（秘密经 stdin，不打印；`MACXTERM_HOME` 可隔离目录）。**未覆盖**：真实 SSH 连接上的自动重连集成（Manager 提供回调式 connect 闭包，UI 需把 SSHConnection.connect 传进去并调用 connectionLost）；sudo/SSH agent 凭据。
7. **主界面已实现**（按 `pixel-spec.md`，代码位于 `Sources/MacXterm/UI/`，共 13 个 Swift 文件）：`main.swift` 无参数启动 `MXAppDelegate` → `MXMainWindowController`；`.app` 与 `swift run MacXterm` 共用该入口。深色基准 + `MXTheme` 深浅色 token（⌘T 菜单切换），原生透明标题栏留 28px 交通灯空间、屏幕顶部 App 菜单、系统 overlay 滚动条；工具栏、标签栏（快速连接 `user@host`）、会话树、主页、终端/分屏、SFTP 本地/远程面板与状态栏均已落地。RDP 证书提示由 `RDPCertificateAlert` 接入。
   - **与功能层连接点**：`SessionService` 负责 INI 导入/导出、`sshConfig(forSession:credentials:)` 与 `startRDP`，配合 `SessionStore` 及 `MACXTERM_HOME`；`KeychainCredentialStore` 提供 SSH/RDP 凭据。本地终端与 PTY 由 `TabManager` 创建/切换/分屏/路由输入与 resize，底层 `PtySession` 的输出经 `onOutput` 回到 `MXTerminalSplitView`。SSH 由 `MXSSHReconnectController` 封装 `SSHConnection` + `SSHSession` 与 `ConnectionManager`，首次主机密钥用原生 `NSAlert` 显示 SHA-256 指纹供确认并在当前会话内缓存，断线按指数退避自动重连，状态显示在状态栏，菜单提供「立即重连 SSH」「停止自动重连」；RDP 经 `SessionService.startRDP` 创建 `RDPClient` 并传 `RDPCertificateAlert.prompt`，返回客户端由控制器持有；侧栏 SFTP 面板用 `LocalSftpClient` 浏览本地目录，用 `RemoteSftpClient` 连接远程主机并支持上传/下载/新建目录/重命名/删除，密码按会话主键从钥匙串读取、不进入控件或日志。
   - **长尾面板**：`MXLongTailActions.swift` 提供宏录制/回放（显式敏感标记、按窗格 UUID 回放）、多重执行（明确多选窗格，逐格写入）、SSH 转发（本地/远程/动态，仅 ssh-agent 与无口令私钥）、串口（必须选择设备并勾选 TX–RX 回环确认）、VNC 图形显示（Tight/ZRLE/Hextile/CopyRect/Raw 编码 + 键鼠与滚轮）和 ZModem 传输面板（另有终端自动接管，见下）。
   - **本轮补齐**：标签独立关闭按钮（×）与垂直分屏 ⇧⌘D；SFTP 远程私钥认证（Ed25519/ECDSA）、递归目录上传/下载、取消、连接/空闲超时与幂等读写重试；终端宽字符/组合 emoji 两列绘制与流式 UTF-8 解码。（以上为上一轮状态，RSA/agent/bcrypt 认证与 SFTP 续传等已由下一轮补齐，见下条。）
   - **系统 ssh 回退与 SFTP/宽度补齐**：RSA 私钥、ssh-agent、bcrypt 加密私钥的 SSH 终端与远程 SFTP 改走 `/usr/bin/ssh`（`SystemSSHSession`、`SystemSSHSftpTransport`，判定见 `SystemSSHSupport.systemSSHAuthentication(for:)`）；密码与 Ed25519/ECDSA 明文私钥继续走 NIOSSH。回退路径的主机密钥由 `ssh-keyscan` 获取：终端确认整组密钥，SFTP 只确认并信任首选的一个密钥（`pinned` 也必须命中首选，`acceptAny` 接受首选，`custom` 拒绝），确认后写入 0600 临时 known_hosts（`StrictHostKeyChecking=yes`、`GlobalKnownHostsFile=/dev/null`、不读用户 ssh_config），结束即删除；bcrypt 口令仅经一次性 AF_UNIX askpass socket 传递，不进参数、环境变量值、日志或普通文件。主界面 SSH 会话无密码/私钥且检测到 `SSH_AUTH_SOCK` 时自动使用 ssh-agent，亦可用会话选项 `macxterm.ssh.agent=1`；SFTP 面板新增「使用 ssh-agent」复选框。SFTP 递归上传/下载跳过符号链接（不跟随，状态栏提示跳过数量，直接选中的符号链接被拒绝），下载/上传写 `.macxterm-part` 临时文件，仅当已有临时文件是普通文件且小于待传文件时从偏移续传（大于等于待传文件时删除重写；临时文件路径为目录、符号链接或其他非普通文件时拒绝且不删除）；完成后优先用 `posix-rename@openssh.com` 原子替换，服务端不支持时退回标准 RENAME 的备份-替换-回滚路径（非原子，但不会先删除旧目标）；失败或取消默认清理临时文件（`SftpPartialPolicy.keepForResume` 可保留供续传，下次重新核对大小与类型）；等待槽改为按请求独立登记、取消唤醒全部等待者，连接状态与 NIO 对象加锁，列目录与传输互斥。终端宽度改为生成的 Unicode 16.0.0 `Emoji_Presentation` + `East_Asian_Width` 表（默认文本呈现字符宽 1、带 VS16 宽 2，CJK/韩文/全角保持宽 2）。
   - **联调与测试（截至本轮）**：`SFTPSshdIntegrationTests`（设 `MACXTERM_TEST_SFTP_SSHD=1`）在隔离 sshd + sftp-server 上实测 13 项：Ed25519 往返、RSA 纯 Swift、bcrypt（aes256-ctr）纯 Swift、legacy bcrypt（chacha20-poly1305）系统回退与 askpass、错误口令（keyFailed）、ssh-agent 纯 Swift、未确认主机密钥拒绝（系统回退与纯路径 custom 拒绝）、续传/清理/原子覆盖、符号链接跳过、legacy bcrypt 终端交互 shell（回显与退出码 7）、旧大临时文件重写、非普通临时文件路径拒绝、非首选 pinned 主机密钥拒绝；`PureSwiftSSHSshdIntegrationTests`（设 `MACXTERM_TEST_PURESWIFT_SSHD=1`）6 项：纯 Swift 明文 RSA、bcrypt（aes128-ctr Ed25519、aes256-cbc RSA 等）、ssh-agent RSA/Ed25519 以及慢/挂起/关闭取消（含同连接事件循环定时器响应）的交互 shell（退出码 7）与 SFTP 往返；`VNCEncodingTests` 25 项（新增 5 项：持久 raw 流后续块以合法头两字节开头不被误重置、中途带头新流替换未结束旧流、超限无部分输出、JPEG 三类上限与 EXIF 旋转显示尺寸）；`ZModemAutoTests` 41 项（纯路由、尾包过滤、视图级假引擎、真实 lrzsz 自动收发、同名保护、取消清理、环境变量、真实 PTY 观察）；`SystemSSHTests` 8 项、`TermWidthTests` 18 项、`PtyLifecycleTests` 4 项（新增原始二进制写入往返）。全套 361 项 0 失败（默认跳过 29 项回环/硬件依赖；启用后仅跳过物理串口 1 项）；UI 兼容测试 35 项通过。新增 `ZModemTailPolicyTests` 5 项（扫描器跨块/双尾随、闸门只放行单一收尾帧、异常残片丢弃）与 `ZModemLocalTerminalTests` 4 项（真实本地 PTY+lrzsz：3 MiB 接收、连续两次接收、同名冲突失败、注入来源 600 KB 发送；断言引擎写回的原始帧、输入前可见提示符、后续命令输出、隔离 zsh 历史仅含真实输入、冲突不覆盖）。
   - **功能缺口补齐（并行子代理）**：VNC 新增 Tight/ZRLE/Hextile/CopyRect 解码与滚轮（`VNCEncoding.swift`、`VNCClient.sendWheel`、`MXVNCFrameView.scrollWheel`；编码协商顺序 Tight→Tight PNG(-260)→ZRLE→Hextile→CopyRect→Raw，Tight 支持 Basic/Fill/JPEG/Palette/Gradient 与 PNG；仅保证 32bpp depth24 true-color）。ZModem 新增终端流自动接管（`ZModemStreamRouter`、`ZModemAutoSession`、`ZModemTailFilter`、`ZModemTransportWatchdog`；尾包过滤窗默认静默 0.6 秒、最长 1.5 秒；10×CAN 取消；进度统计与 `ZModemSendSourceStore` 发送来源；`MACXTERM_LRZSZ_BIN`/`MACXTERM_ZMODEM_DIR`）。纯 Swift SSH 认证补齐：`OpenSSHBcrypt.swift` 实现 bcrypt_pbkdf 与 AES-128/192/256-CTR、AES-128/192/256-CBC 解密（Ed25519/ECDSA/RSA；实测 OpenSSH 的 CBC 私钥尾部并非严格 PKCS#7，而是 OpenSSH 填充；合法 PKCS#7 剥离失败时交 checkint 校验，错误口令仍明确报错）；`Vendor/swift-nio-ssh`（0.15.5 本地副本，保留 LICENSE，仅认证签名相关文件改动）新增自定义公钥同步/异步签名入口，`SSHConnection` 接入 RSA（rsa-sha2-512/256、ssh-rsa）与 ssh-agent（RSA/Ed25519/ECDSA），`SSHAgentSigner.swift` 在专用串行队列执行阻塞 agent 签名（默认超时 12 秒，可注入；成功/失败/超时/取消仅完成 promise 一次）；`SystemSSHSupport` 仅在 bcrypt 使用 chacha20-poly1305@openssh.com 且带口令时保留系统回退；SFTP 与终端的 RSA、六种 AES bcrypt、ssh-agent 均走纯 Swift 认证。
   - **当前未覆盖**：纯 Swift bcrypt 解密支持 AES CTR/CBC、3des-cbc 与 aes128/256-gcm@openssh.com；仅 `chacha20-poly1305@openssh.com` 带口令时回退系统 ssh（错误口令不回退）。默认不读用户 `~/.ssh/config`；显式设置 `MACXTERM_SSH_CONFIG` 时按白名单解析并支持 ProxyJump；ssh-agent 签名超时/取消后，阻塞在 socket 的专用串行队列线程可能直到 socket 5 秒收发超时或对端关闭才释放（不再占用 NIO 事件循环，认证返回不被拖延；异常慢速滴流 agent 仍占用该连接串行队列）；VNC 高级编码仅保证当前协商的 32bpp depth24 true-color，Tight PNG（-260 协商、0x0A PNG 签名）已支持解码，未对接真实 VNC 服务器；持久 zlib 流若“形似头的延续”偶然被旧流成功解出则无法判定服务器意图；JPEG 上限依赖 ImageIO 正确报告尺寸，合法超大源会安全拒绝；EXIF 5–8 已按方向实际旋转像素（ImageIO 变换）；ZModem 自动接管覆盖本地 PTY 与 SSH 终端，串口面板（独立 `MXSerialPanelController`）未接入；取消瞬间已在途的 ZDATA 可能短暂显示，完成接收后孤立无换行 `OO` 与普通文本存在固有歧义（以静默/提示符规则缓解：超时时仅当 `OO` 后剩余可打印文本像 shell 提示符 `$ `/`% `/`# `/`> ` 才剥离 `OO`，否则如无换行 `OOPS` 整体按普通文本放行；恰好只有 `OO` 且静默到期仍按尾包吞掉，若真实正文 `OO` 与后续换行间隔超过静默窗仍可能丢失该两字母）；默认无待发送文件时回写 10×CAN 取消（真实 App 整窗走查已覆盖面板选文件后的 `rz` 自动发送与 `sz` 接收）；非标准对端若已退出却从未发送 ZFIN，闸门不会闭合、显式 CAN 仍可能进入 tty 输入（lrzsz/常规协议路径不受影响）；SFTP 续传只比较大小不校验内容，标准 RENAME 的备份-回滚回退非原子且断线可能遗留 `.macxterm-backup-*`，同名既有普通 `.macxterm-part` 视为续传片段，符号链接一律跳过；像素叠图比对未做（仓库无参考截图）。
   - **质量收尾（并行子代理 + 主代理真实 GUI 走查）**：① VNC 加固：`VNCPersistentZlibStream` 优先延续现有流，仅无流/流已 `Z_STREAM_END`，或延续失败且输入像 zlib 头时才重建带头流（解压先写本地缓冲、限制 `maxOutput`、失败释放并作废；Tight reset 位仍强制重置）；Tight JPEG 解码前限制源像素默认 24,000,000、单边 8192、每轴 ≤ 目标矩形 8 倍（支持 EXIF 旋转显示尺寸），超限抛 `DesktopError.invalidFrame`；② SSH 加固：`SSHAgentSigner` 异步签名（默认 12 秒超时、可注入、超时/取消/关闭仅完成一次、event loop 不阻塞）、六种 AES bcrypt 支持、P-384/P-521/RSA 4096 覆盖；独立 `/tmp` 副本构建成功并 49/49 通过（含慢/挂起/关闭取消假 agent、真实隔离 sshd 的 bcrypt aes128-ctr/aes256-cbc 与慢/挂起/关闭取消 agent）；③ ZModem：尾包过滤窗、10×CAN 取消、断线/PTY 退出回收、进度回调、发送来源共享、工具/接收目录环境变量（子代理隔离测试 37/37；真实 lrzsz 与隔离 sshd 交互压测连续两次 36/36，共 72/72）；④ 主代理真实 GUI 走查发现并修复三处真实缺陷：`MXVNCFrameView.draw` 对翻转视图使用 `NSImage.draw(..., respectFlipped: true)`，此前远端帧上下颠倒且指针 y 坐标反向（修复后 Tight/ZRLE/Hextile 真实窗口画面方向正确）；本地 PTY `splitView.onInput` 原经 `String(decoding:as: UTF8.self)` 写入，会破坏 ZMODEM 二进制（收方向侥幸通过、发方向停在握手），新增 `PtySession.write(data:)` 与 `TabManager.write(data:to:)` 原始字节通道及 `testRawBinaryWritePreservesInvalidUTF8Bytes`；`scripts/bundle-app.py` 未复制 SwiftPM 资源包，打包后的 `.app` 启动即因 `Bundle.module` 找不到 `MacXterm_MacXterm.bundle` 崩溃，现复制 `MacXterm_MacXterm.bundle`、`swift-crypto_Crypto.bundle`、`swift-nio_NIOPosix.bundle` 到 `Contents/Resources`，缺少主资源包直接报错。真实 GUI 走查结果：打包后的真实 `MacXterm.app`（隔离 HOME/`MACXTERM_HOME`/`MACXTERM_ZMODEM_DIR`）主界面与终端完整渲染，通过 AppleScript 键盘事件在真实终端运行 `sz payload.bin` 接收 3 MiB 成功——横幅“ZModem 正在接收… ↗… ↙…”与底部状态“ZModem 传输完成：1 个文件”，`payload.bin` 逐字节一致，随后 `echo AFTER_REC_GUI_OK` 正常回显且无尾包乱码；同一真实 App 终端运行 `rz` 且未选择发送文件时即时显示“ZModem 已取消：没有待发送文件”，远端 rz 退出并回到 shell；真实 PTY harness（生产 `MXAppDelegate`/菜单/主窗口/PTY，注入待发送文件）收发双向 3 MiB / 1.5 MiB 逐字节一致并验证进度与终端恢复；VNC 用真实 NSWindow harness 经本地回环 RFB（明文、`allowUnencryptedNone` 仅限本地测试）渲染 Tight/ZRLE/Hextile 彩色测试卡，合成 `NSEvent` 滚动触发服务器收到垂直按钮 5（mask 16）与水平按钮 7（mask 64）的按下/释放；SFTP 面板真实 NSWindow 渲染远程模式，「使用 ssh-agent」复选框可见可点击（状态 0→1）。系统级 CUA 对该临时 harness 的访问审批超时，因此 VNC/SFTP 与合成输入走进程内真实 NSWindow harness，真实 App 走 AppleScript；截图/临时脚本在 `/tmp/mx-gui-walk`，未入库。复核后追加修复：尾包过滤窗内无换行 `OOPS`（单块或跨块）不再误吞开头 `OO`（仅当剩余可打印文本像 shell 提示符时剥离孤立 `OO`；新增 `ZModemAutoTests` 用例，总数 35）；`splitPane` 渲染新窗格后调用 `configureZModemViews()`，分屏新窗格同样继承面板最近选定的发送文件。
   - **复核整改（ZModem 出站尾帧与真实 App 整窗发送）**：独立复核发现真实 App 接收后 `.zsh_history` 出现协议残片，且真实 App 面板选文件后 `rz` 自动发送整窗走查缺失；本轮先复现再修复。根因：真实 PTY 下远端 `sz` 发 ZFIN(+OO) 后，本地 `rz` 连发 3 个相同 ZFIN 应答，远端只消费第一个即退出并恢复 tty；其余应答经 `forwardZModemOutput` 写入 PTY 输入队列被 zsh 当命令，且远端提示符到达时仍被路由给引擎而丢失。修复：新增 `ZModemOutboundTailGate.swift`；`ZModemInboundTerminationScanner` 在完整 ZFIN（含成对 CR/LF/0x8a 尾随、可跨块）处标记对端结束；`ZModemOutboundTailGate` 接收方向仅放行首个完整 ZFIN 应答、发送方向仅放行首个 `OO`，重复尾帧/残片全部丢弃；`peerDone` 后入站仍完整喂给引擎（本地 `rz` 仍需远端 OO 收尾）并镜像缓存，会话结束/取消时只把去掉纯协议尾控制后的提示符等普通内容交给尾包窗口回放；对端已结束后的取消/teardown 不再向 tty 发 CAN；`splitPane` 与标签呈现均注入共享发送来源。真实 App 复位证据（全新隔离 HOME/`MACXTERM_HOME`）：接收 3 MiB 逐字节一致，完成横幅/状态栏出现时提示符 `small32@MacBookAir transfer %` 已立即可见（`/tmp/mx-gui-walk/real3-recv-prompt.png`），随后键盘输入 `echo REAL3_RECV_AFTER_OK` 正常回显输出（`real3-after-echo.png`），退出后 `/tmp/mx-gui-walk/home3/.zsh_history` 恰为 `sz payload.bin` 命令、`echo REAL3_RECV_AFTER_OK`、`exit` 三行（159 字节），无 `**080…` 或控制字节前缀；修复前已在 `home2` 重新复现同一污染（`**0800000000022d`、`?**0800000000022d`、`?echo REAL2_AFTER_RECV` 与 `zsh: no matches found: ?echo`）。真实 App 面板发送：经「工具 → ZModem 传输」打开真实面板，点击「选择…」在 NSOpenPanel 选中 `/private/tmp/zdm-src.bin`（面板「本地」字段回显 `/private/tmp/zdm-src.bin`，由 `chooseLocal` 写入 `ZModemSendSourceStore`；截图 `/tmp/mx-gui-walk/real4-panel-selected.png`），关闭面板后在真实终端由 AppleScript 键入 `rz`，未注入任何内存闭包；App 经 `MXMainWindowController.configureZModemViews` 注入的来源自动发送，远端 `/tmp/mx-gui-walk/sent4/zdm-src.bin` 1,572,864 字节与源逐字节一致，横幅/状态栏“ZModem 发送完成”，提示符 `small32@MacBookAir sent4 %` 立即可见（`real4-send-prompt.png`），`echo REAL4_SEND_AFTER_OK` 正常输出（`real4-send-after-echo.png`），退出后 `home4/.zsh_history` 恰为 `rz` 命令、`echo REAL4_SEND_AFTER_OK`、`exit` 三行（144 字节），无尾帧污染。正式回归：`ZModemTailPolicyTests` 5 项 + `ZModemLocalTerminalTests` 4 项（覆盖连续二次接收每轮仅一个 ZFIN 应答、同名冲突失败后提示符/后续命令/干净历史/不覆盖、真实 PTY 发送）全部通过；全套 361 项 0 失败（默认跳过 29，启用后仅跳过物理串口 1 项）。最终重新打包的 App（可执行文件 SHA-256 前缀 `d0c28342000123cfbaf1a723`）再次整窗复验：接收 `final2-recv-prompt.png`（完成后提示符立即可见）/`final2-recv-after-echo.png`，`/tmp/mx-gui-walk/home5/.zsh_history` 160 字节三行（`sz` 命令、`echo FINAL2_RECV_AFTER_OK`、`exit`）；面板选文件 `final2-panel-selected.png`、发送 `final2-send-prompt.png`（提示符立即可见）/`final2-send-after-echo.png`，`/tmp/mx-gui-walk/home6/.zsh_history` 145 字节三行（`rz` 命令、`ECHO FINAL2_SEND_AFTER_OK`、`exit`；该次 AppleScript 键入的 `echo` 呈现为大写，输出 `FINAL2_SEND_AFTER_OK`，屏幕/历史均无协议尾包），1.5 MiB 文件逐字节一致。复核的可选体验建议（以文件为中心的进度文案/横幅遮挡、一次性发送授权、结果直达文件、接收前预览、传输记录中心）非本次阻断项，未扩大范围实施；保留现有共享最近发送来源与双向协议字节进度语义。
   - **后续体验与授权收紧（本轮）**：① 发送授权从进程级 `pendingSendFile` 改为 `ZModemSendSourceStore` 按窗格保存 `ZModemSendAuthorization`（文件、授权目标、到期时间；默认 300 秒），`MXLongTailActions.showZModem` 传入当前活动窗格；`MXMainWindowController.configureZModemViews` 仅注入本窗格的候选/授权/消费/撤销闭包，`cleanupPane`、SSH 退出/断线与面板关闭均撤销该窗格授权与待确认请求。远端 B01 无有效授权时 `ZModemAutoSession` 抛 `.needsSendConfirmation(file:size:)`，视图记录 `pendingZModemSendRequest` 并弹窗展示文件名、大小、目标主机；允许一次才 `approve` 成一次性授权并重放真实 `**\x18B01` 引导头，拒绝回写 CAN 且不启动引擎；引擎成功启动时才 `consumeAuthorization`，启动前失败/取消归还；消费回调在 condition 锁外执行，已启动的传输取消后不会恢复一次性授权（新增回归测试 `testCancelAfterEngineStartedDoesNotRestoreConsumedAuthorization`）。`ZModemAutoSession` 另记录发送文件大小供进度百分比；新增 `ZModemPresentation.swift` 的 `ZModemTransferSummary`/`ZModemTransferPhase`。② 进度/提示：终端画布不再绘制悬浮横幅（消除遮挡首行），状态栏显示文件中心进度与“在 Finder 中显示/显示发送文件”可点击动作（`MXStatusBarView.actionTitle/onAction`）；`ZModemKnownOutput.cleaning` 只精确清洗 `rz (lrz) waiting to receive.` 后的陈旧 `%` 并补换行。③ 出站闸门修正：`ZModemOutboundTailGate` 接收方向只返回首个完整 ZFIN 帧本身，丢弃此前所有散落前缀（OO/CRLF/CAN/半帧/裸 hex），补逐字节与整块前缀向量测试。④ 测试：新增/改写 ZModem 面板按窗格授权、一次性消费与过期、跨窗格隔离、拒绝与删除文件、批准一次后再次确认、状态栏点击、前缀向量等；相关套件 93 项 0 失败，仓库内兼容驱动 `scripts/run-xctest-compat.py` 全量 340 项 0 失败（默认跳过 29）。⑤ 发布工程：新增 `scripts/check-release.py`（架构/ad-hoc/Developer ID/公证自检，当前 arm64 ad-hoc 包 `--require-universal` 正确报 2 项不满足）、`scripts/build-universal.sh`（arm64/x86_64 交叉构建与合并；本机 Homebrew FreeRDP 3.35.0 仅提供 arm64_tahoe bottle，脚本已实测在缺少 x86_64 FreeRDP 时明确退出 2，不能产出完整 Universal `.app`；x86_64 的 MacXterm CLI 交叉构建产物经 Rosetta 冒烟返回 0）、`.github/workflows/ci.yml`（macOS build + 仓库兼容驱动测试，实际托管运行未在本机验证）。⑥ 真实 App 整窗走查（桌面解锁后补测，打包后的 arm64 ad-hoc `build/MacXterm.app`，隔离 HOME `/tmp/mx-gui-walk/r9-home2`）：(a) 面板“选择…”经真实 NSOpenPanel 选中 `/tmp/mx-gui-walk/r9-src/r9-upload.bin` 后关闭面板，在真实终端键入 `rz`，自动发送 1,572,864 字节逐字节一致；状态栏显示“ZModem 发送完成：r9-upload.bin”与“显示发送文件”，点击该按钮成功在 Finder 打开并选中源文件（`/tmp/mx-gui-walk/r9i-finder-send.png`）；(b) 授权消费后同窗格再次 `rz` 出现真实系统模态 `NSAlert`：“确认发送文件？远端 本地终端 请求接收文件：r9-upload.bin (1.6 MB) 路径：/private/tmp/mx-gui-walk/r9-src/r9-upload.bin 允许后仅此窗格可发送一次。”，按钮“拒绝/允许一次”；拒绝后无新文件并回到 shell，`echo R9_AFTER_REJECT` 正常；(c) 再次弹窗点击“允许一次”，发送中状态栏显示“ZModem 正在发送… r9-upload.bin · 已发送 0% (0 字节 / 1.5 MB)”，完成后“ZModem 发送完成：r9-upload.bin”与“显示发送文件”按钮可见，文件逐字节一致，终端提示符恢复；(d) 允许并消费后第三次 `rz` 再次弹窗（`/tmp/mx-gui-walk/r9j-second-full.png`），拒绝后无新文件，`echo R9_AFTER_SECOND_REJECT` 正常；退出后隔离 `.zsh_history` 仅真实输入命令，无 `**080…` 或其他协议尾帧。此前进程内真实 AppKit harness（`/tmp/mx-gui-walk/AuthorizationHarness`）的记录保留为辅助证据：面板在窗格 A 选文件只授权 A；在另一标签 B 执行 `rz` 不发送、无落盘；回到 A 执行 `rz` 发送一次并消费授权（`/tmp/mx-abd-probe/auth-harness18.out`）。真实 App 接收 3 MiB 的截图显示无悬浮横幅、状态栏以文件中心进度，真实 App 退出后历史仍无尾帧。

   - **功能完善（本轮，主代理串行落地）**：① ZModem 显示：`ZModemKnownOutput.cleaning` 现剥离 `rz (lrz) waiting to receive.` 后陈旧 `%` 并补换行，在终端渲染与尾窗回放两条路径统一调用；真实打包 App 走查 `/tmp/mx-gui-walk/r10-wait-fix.png` 显示提示独立成行、`echo R10_AFTER_WAIT_FIX` 和提示符干净，发送文件 1,572,864 字节一致；② VNC：`decodeTightJPEG` 按 EXIF 5–8 实际旋转像素（此前仅用于尺寸限额），`decodeTight` 支持 Tight PNG（0x0A 带 PNG 签名时按 PNG 解码并复用同样的尺寸上限，非 PNG 兼容旧无 zlib 原始像素），`VNCByteReader.pushBack` 支持回退，`VNCPixelFormat` 通用真彩解码支持 16bpp RGB565 Raw 矩形；新增 Tight PNG/EXIF 6/16bpp 测试；③ SSH：`SSHAgentSigner` 增加 `SSHAgentSignState` 主线程状态回调与 `cancelPending`，`SSHConnection`/`MXSSHReconnectController` 透传 `onAgentSigningState`/`cancelAgentSigning`，主窗口在等待 agent 时显示“取消等待”状态栏动作并在系统 ssh 回退时显示说明；④ SFTP：`SftpResumeVerification` 与 `SftpPartialPrefix` 在上传/下载续传前核对前缀内容（仅宣称已核对前缀，不宣称整文件校验），不一致则丢弃旧临时文件重传；`RemoteSftpClient.onResumeVerification` 接入 SFTP 面板状态栏；RENAME 回滚失败时把备份路径写入错误；新增 `SftpResumePrefixTests`。⑤ 测试：全套 361 项 0 失败（默认跳过 31），相关套件 93 项 0 失败；`/tmp/mx-abd-probe/repo-driver-r10.out`、`/tmp/mx-abd-probe/r10-focused.out`。⑥ 未做/边界：仅 ChaCha20-Poly1305 私钥解密未自研（仍回退系统 ssh）；3DES-CBC 与 AES-GCM 已纯 Swift 支持；默认不读取用户 `~/.ssh/config`，显式设置 `MACXTERM_SSH_CONFIG` 后按白名单解析并支持 ProxyJump；未接入真实 VNC/RDP 服务器；ZModem 串口自动接管已通过 `ZModemSerialBridge` 接入 `MXSerialPanelController`（默认关闭需显式勾选；使用首个有效的 ZModem 面板授权并一次性消费；PTY + 真实 lrzsz 收发测试通过，未做物理串口硬件实测）。
   - **独立复核（review-r10）阻断修复**：① ZModem `ZModemKnownOutput.cleaning` 改为扫描整块中的等待提示并剥离陈旧 `%`，`ZModemKnownOutputPending` 仅暂存 ≥4 字节 waiting 前缀/完整提示，解决提示位于块中间或 `%` 跨调用时的拼接；② `VNCByteReader.pushBack` 增加流式读回退缓冲（真实 `VNCClient` 使用流式 reader），`applyingEXIFOrientation` 改用 ImageIO `kCGImageSourceCreateThumbnailWithTransform` 精确处理 EXIF 5–8（新增 5/7/8 与流式 pushBack 测试）；③ `MXSSHReconnectController.openConnection` 在 `conn.connect()` 前登记连接，使 agent 等待时“取消等待”按钮能立即取消在途签名，`SSHAgentSigner.emit` 移出锁；④ SFTP 上传读句柄 `defer` 关闭、`MXSFTPPanelView` 回调切回主线程、前缀读取失败改为 `.metadataOnlyRestarted`。最终全套 **361 项 0 失败**（默认跳过 31），相关套件 **93 项 0 失败**（`/tmp/mx-abd-probe/repo-driver-r10b.out`、`/tmp/mx-abd-probe/r10-focused2.out`）。
   - **串口 ZModem 自动接管（本轮补齐）**：新增 `ZModemSerialBridge`（复用 `ZModemStreamRouter`、`ZModemAutoSession`、`ZModemInboundTerminationScanner`、`ZModemOutboundTailGate` 与 `ZModemKnownOutput`，只把非协议文本交串口面板显示），`MXSerialPanelController` 增加“启用 ZModem 自动接管（需本机 lrzsz）”复选框（默认关闭）与 0.2 秒尾包定时驱动；在串口面板单独选择发送文件，授权仅供当前串口通道一次性消费，关闭串口或面板即撤销，不借用终端窗格的授权。`ZModemSerialBridgeTests` 用 PTY + 真实 lrzsz 验证自动接收 200,000 字节与自动发送 120,000 字节、授权消费与二进制不入文本区（`/tmp/mx-abd-probe/r10-serial4.out`）。物理串口硬件未实测，跳过数上升为默认 31（含 2 项串口桥需 lrzsz）。
   - **复核（review-r10b）串口写满修复**：`SerialPort.writeAll` 在 EAGAIN 时用 `poll(POLLOUT)` 写满整帧，`MXSerialPanelController` 的桥写操作改到专用串行队列避免阻塞 UI 或截断 ZMODEM 帧；新增 `SerialTests.testWriteAllWritesFullFrameUnderBackpressure`（128KiB 背压）。最终全套 **361 项 0 失败**（默认跳过 31），相关套件 **93 项 0 失败**（`/tmp/mx-abd-probe/repo-driver-r10e.out`、`/tmp/mx-abd-probe/r10-focused4.out`）。
   - **SSH 加密与白名单配置（本轮）**：`OpenSSHBcrypt` 新增 `3des-cbc` 与 `aes128/256-gcm@openssh.com` 私钥解密（GCM 读取 `encrypted` 字符串后独立 16 字节 tag，nonce 直接使用派生 iv）；`OpenSSHEncryptedCipherCrossCheckTests` 用 `ssh-keygen -Z` 临时密钥交叉验证 3DES/AES-GCM 与错误口令拒绝，`SystemSSHSupport` 仅对 chacha20-poly1305 保留系统 ssh 回退。新增 `SSHConfigWhitelist`：仅解析 `Host/HostName/User/Port/IdentityFile/ProxyJump`，拒绝 shell 元字符与路径穿越，生成 0600 临时 `-F` 配置（内部别名 `macxterm-final-target` 避免跳板机自代理递归，`Host *` 强制 `StrictHostKeyChecking yes` + 临时 `known_hosts` + `GlobalKnownHostsFile /dev/null`）；`SystemSSHSupport.prepareHostKeys` 对最终目标与每一跳分别 keyscan/确认并写入多目标 `known_hosts`。默认不读用户 `~/.ssh/config`，仅显式设置 `MACXTERM_SSH_CONFIG` 时启用。`SSHProxyJumpIntegrationTests` 用两个隔离回环 sshd 验证真实双跳 ProxyJump 与严格主机密钥校验。全套 **361 项 0 失败**（默认跳过 31），SSH 专项 **59 项 0 失败**（`/tmp/mx-abd-probe/repo-driver-ssh.out`、`/tmp/mx-abd-probe/ssh-focused.out`）。
   - **独立复核（review-ssh-r11）阻断修复**：① `SSHConfigWhitelist` 保留全部白名单段，临时 `-F` 配置复现跳板机 `Host` 别名解析，`knownHostsTargets` 解析跳板机别名并去重，`ProxyJump none` 不再扫描；`SSHProxyJumpIntegrationTests` 改为别名式 `ProxyJump user@bastion` 双 sshd 真双跳通过；② `SftpClient.confirmSystemHostKeyDisplay` 在无确认回调时按 pinned 指纹集合校验而非一律拒绝，新增 `SftpPinnedHostKeyDisplayTests`；③ `MXSSHReconnectController` opt-in 主机密钥确认纳入 `approvedFingerprints` 缓存；④ 文档旧段落全面同步。最终全套 **361 项 0 失败**（默认跳过 31），SSH 专项 **59 项 0 失败**（`/tmp/mx-abd-probe/repo-driver-ssh2.out`、`/tmp/mx-abd-probe/ssh-focused2.out`）。
   - **MACXTERM_SSH_CONFIG 隔离验证（本轮）**：新增 `scripts/verify-ssh-config-optin.py`（临时 HOME + 临时密钥 + 两个回环 sshd + 隔离 `ssh_config.isolated`，导出 `MACXTERM_SSH_CONFIG` 后运行全量兼容驱动并自动清理）；`SSHConfigOptInIntegrationTests` 通过 `MACXTERM_SSH_CONFIG` 环境变量走真实 opt-in 路径（`resolvedTargetIfOptedIn` → `prepareHostKeys` → `makeTerminalArguments` → `/usr/bin/ssh` 别名式 ProxyJump 双跳），验证危险指令忽略、严格主机密钥确认/拒绝、临时 `-F`/`known_hosts` 0600 与清理；`SSHConfigMultiHopTests` 覆盖多跳别名；修复多跳 `ProxyJump` 逗号后空格在校验前规范化。最终全套 **361 项 0 失败**（默认跳过 31），SSH 专项 **59 项 0 失败**（`/tmp/mx-abd-probe/optin-script4.out`）。
   - **复核整改（独立复核未通过项）**：① `SSHConfigWhitelist.makeTemporaryConfig` 改为「内部目标别名 → 严格 Host * → 原始顺序的全部 Host 段 → 末尾默认 IdentityFile」，使生成的 `-F` 与 `resolvedJump` 的 OpenSSH 首匹配语义完全一致；`SSHConfigOptInIntegrationTests` 增加 `Host bastion` / `Host final.test` 在后、`Host *` Port 22/User nobody 在后的顺序冲突场景并断言段序与真实双跳通过；② `scripts/verify-ssh-config-optin.py` 增加 `--keep-running`（`start_new_session=True` 保留夹具与 sshd，打印手动停止命令），README 改为引导使用 `--keep-running` 并说明不要用系统 ssh 直接读取含危险指令的源配置；③ 修复 `!` 否定 Host 模式在生成临时配置时被拒（仅 Host 模式允许前缀 `!`，其余值仍拒绝）。全套 **361 项 0 失败**（默认跳过 31），`/tmp/mx-abd-probe/optin-final-fix2.out`。
   - **最终复核与语义补齐**：`sectionMatches` 实现 OpenSSH Host 段否定模式排除语义（`Host !bad *` 排除 bad），`SSHConfigNegatedHostTests` 增加被排除主机断言；`README.md` 与 `ROADMAP.md` 同步 `--keep-running` 手动试连流程。`--keep-running` 实测保留 `CONFIG_EXISTS` 且测试 `345/31/0`，手动清理后 `CLEANED`（`/tmp/mx-abd-probe/optin-keep-final.out`）；最终全量 `/tmp/mx-abd-probe/optin-final-neg.out`（345/31/0）、构建 `/tmp/mx-abd-probe/build-optin-final3.log` 零源码警告、打包 `/tmp/mx-abd-probe/bundle-optin-final3.log` rc=0 + `codesignOK` + `check-release` 基础自检通过。
   - **三项完善（本轮，用户指定 1/2/4）**：① 桌面协议：`VNCTLSLoopbackServer` 与慢速分片/16bpp/24bpp/Tight PNG/EXIF 5–8/断线重连回环夹具（VNC 35 项通过），TLS-first 握手前断连/重置统一映射为 `tlsFailed`，正常断连映射为 `.closed`；RDP 证书例外改为按 SHA-256 指纹核对（`RDPCertificateExceptions.matches`），同 host:port 换证书时旧例外失效并重新提示，新增 `testChangedCertificateFingerprintInvalidatesRememberedException`；串口取消路径用确定假引擎验证 10×CAN 完整写满。② SSH opt-in：新增 `MacXterm ssh-config <path> --check` 只读预检、`SystemSSHSupport.prepareGroupedHostKeys` 每跳结构化确认（主窗口接入分组文案与缓存）、`SSHConfigOptInStatus` 纯 Swift 会话状态栏提示。③ 界面与传输：`MXStatusBarView` 对窄窗口/长路径/长状态文本做省略截断并保护动作按钮不重叠；`MXTransferHistory` 最近 30 条记录、工具菜单「最近传输」子菜单与 Finder 定位/失败发送一键重试。最终全套 **361 项 0 失败**（默认跳过 31，`/tmp/mx-abd-probe/r13-default2.out`）；界面截图 `/tmp/mx-gui-walk/r13-dark-narrow.png`、`/tmp/mx-gui-walk/r13-light-narrow-final.png`。物理串口、真实 VNC/RDP 服务器未接入。
   - **独立复核（review-r13）阻断修复**：① `RDPClient.init` 后续已取消离线回退，探测失败、例外文件写盘失败或用户拒绝均停止连接；确认的指纹交给 FreeRDP 严格核对，新增 `testExceptionFileWriteFailureDoesNotBypassChangedCertificate`；② `MXTransferRecord` 绑定 `paneID`，菜单重试要求窗格与目标同时匹配，避免同名文件误发；③ 非阻断改进：Tight PNG 协商 -260、纯 Swift opt-in 提示在状态回调中持续可见、`VNCClient` 仅在读到 RFB banner 前把断连映射为 `.tlsFailed`、文档旧句同步。最终全套 **361 项 0 失败**（默认跳过 31，`/tmp/mx-abd-probe/r13-final-all.out`）。
   - **只读独立复核（review-r8）**：对工作树复核未发现授权绕过、重复发送、死锁或发布脚本阻断项；复核后追加：授权消费回调移出 condition 锁（`testCancelAfterEngineStartedDoesNotRestoreConsumedAuthorization`）、引擎创建失败归还授权测试（`testEngineCreationFailureRestoresOneTimeAuthorization`）、状态栏 `actionTitle` 变更/布局时立即清除旧命中区（`MXUITests` 同步断言）。`scripts/run-xctest-compat.py` 默认全量 **324 项、跳过 29、0 失败**；相关套件 **93 项 0 失败**。复核指出 CI 托管、真实 App 模态弹窗/新状态栏与无横幅整窗截图、Universal 整包仍属未完成验收。

   - **复核与验收约束（review-r9）**：真实 App 发送授权/拒绝/允许一次/再次确认、状态栏点击在 Finder 定位以及历史干净均与代码一致；`ZModemKnownOutput` 目前只在尾窗回放时补换行，而远端 `rz (lrz) waiting to receive.` 在接管期间先进入屏幕，真实截图 `r9g-*`/`r9f-echo.png` 仍可能出现 `waiting to receive.echo…` 的行内拼接（无协议尾帧、不影响发送/确认与历史），保留为非阻断显示瑕疵。Finder 定位只做 `activateFileViewerSelecting`，不覆盖已存在的同名目标。

> 后续功能层（2026-12-26）：P5 标签/分屏和多重执行、P7 宏/ZModem/串口已实现并验证。系统 SSH 的三类转发（本地、远程、动态 SOCKS）均通过隔离回环 sshd 的真实字节往返，错误主机密钥被拒绝，停止后监听关闭，未修改用户 SSH 配置。物理串口枚举只看到调试控制台、蓝牙和不能确认外接适配器的节点，未打开未知设备，物理 TX–RX 用例默认跳过；伪终端 20 轮收发及 termios 恢复通过。ZModem 另经隔离 sshd 实测 256 KiB 上传、下载和同名保护通过（临时驱动）。VNC 为原生 TLS-first + 服务器证书验证 + VNC 口令认证（系统信任或指定根）；独立复验通过 TLS 1.2 握手、口令认证（与独立 DES oracle 一致）、ServerInit、2×2 首帧像素与键鼠消息，不受信证书、错误钉扎、主机名不符、TLS 1.1、明文 TCP 和仅 None 服务器均被拒绝且不读取口令；未对接真实 VNC 桌面。复验期间修复了三处回归：认证响应写出顺序、None 后多余字节、DES 密钥参数误传指针。RDP 使用独立 FreeRDP 3 进程及钥匙串密码，参数 `/sec:nla`、`/from-stdin:force` 已按上游源码核对；默认 `/cert:deny` 严格拒绝未登记证书。CLI 的 `rdp` 命令将 `RDPCertificateAlert.prompt` 传给异步 `startRDP`。探测在同一连接上先做 RDP X.224 协商、再握手 TLS；验证失败时，主线程显示 `NSAlert`（服务器、CN、SHA-256 指纹、原因与风险）。默认取消，不取密码。明确点击“跳过并记住”才按主机和端口保存例外（0600，不存凭据）并改用 `/cert:ignore`，可用 `RDPCertificateExceptions.reset(host:port:)` 恢复严格。用户提供的真实 Windows 主机经原生弹窗确认跳过例外后，NLA 认证与图形桌面显示均已实测通过；默认路径仍会拒绝未登记证书。`scripts/bundle-app.py` 可把 FreeRDP 3.35.0 及其 43 个动态库依赖打包到 `MacXterm.app/Contents/Resources/FreeRDP`，改写为 `@loader_path` 引用并做 ad-hoc 签名，应用运行时优先使用内置客户端，无需用户另行安装。主界面已按上述现状接入功能层；未接入项如实列在第 7 条。

## 6. 功能补齐优先级（与用户确认过）

| 优先级 | 功能 | 状态 |
|---|---|---|
| P0 | macOS 编译验证 + 修错 | **已完成**（本地提交 `04c01c0`） |
| P1 | SSH 连接层（SwiftNIO SSH） | **已完成基础能力**（本地提交 `af2fd56`），遗留见第 5 节 |
| P2 | SFTP 远程传输（接 P1 的 SSH 子系统） | **已完成**（本地提交），遗留见第 5 节 |
| P3 | 终端交互完善（真彩色、鼠标、剪贴板、resize 同步） | **已完成**（本地提交），遗留见第 5 节 |
| P4 | 会话管理（连接状态、重连、钥匙串凭据、分组排序） | **已完成**（本地提交），遗留见第 5 节 |
| P5 | 多标签/分屏（多 PTY 实例） | 已实现，主线程调用 TabManager，按窗格 UUID 路由；主界面已接标签切换、水平分屏与关闭当前标签（⌘W） |
| P6 | RDP / VNC | VNC TLS-first + VNC 口令在隔离端点通过成功/拒绝复验；RDP 经独立 FreeRDP 3 进程接入，原生弹窗默认严格、可选跳过并记住例外，真实 Windows 桌面已验收；支持随 App 内置 FreeRDP；主界面已发起 RDP 并接入 VNC 图形面板（Tight/ZRLE/Hextile/CopyRect/Raw 编码与滚轮） |
| P7 | 多重执行、SSH 隧道、串口、ZModem、宏 | 功能接口已实现；三类转发与 ZModem 经隔离 SSH 实测，串口物理回环待确认设备；五项均无主界面入口（宏菜单仅状态栏提示）；详见 README 和 ROADMAP |

## 7. 构建与测试（在 macOS 上）

```bash
git clone https://github.com/small32/MacXterm.git
cd MacXterm
swift build
swift test
```

运行原生主界面：

```bash
open build/MacXterm.app       # 打包产物，或 Finder 双击
swift run MacXterm            # 无参数进入 GUI
swift run MacXterm list       # 带子命令仍为 CLI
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
- **主界面现状**：按 `ROADMAP.md` / `pixel-spec.md` 在 `Sources/MacXterm/UI/` 实现了 AppKit 原生主界面并接入功能层；未接入项见第 5 节第 7 条，不得把功能层可用写成 UI 已完成。
- **资源加载**：sprite 在 `Sources/MacXterm/Resources/Assets/`；SwiftPM 的 `.process` 会把 Resources 平铺进 bundle 根目录（无 Assets 子目录），代码用 `Bundle.module.url(forResource:withExtension:)` 按文件名平铺加载。

## 9. 给接手 Agent 的第一条指令

```
1. 在 macOS 上 clone 仓库，执行 swift build && swift test
2. 打开打包的 MacXterm.app 或运行 swift run MacXterm 启动原生主界面，再按第 5 节遗留项与第 6 节优先级继续补齐
```
