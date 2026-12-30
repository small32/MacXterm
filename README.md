# MacXterm

> **协议说明：** 本项目采用 [MIT + No Capture License (MITNC-1.1)](LICENSE)（SPDX：`LicenseRef-MITNC-1.1`），详见 [LICENSE](LICENSE)。
> **License note:** This project is licensed under the [MIT + No Capture License (MITNC-1.1)](LICENSE) (SPDX: `LicenseRef-MITNC-1.1`). See [LICENSE](LICENSE).


MobaXterm 风格的**原生 macOS 终端**（Swift + AppKit），个人研究用独立实现。

> 当前阶段：原生 AppKit 主界面已按 [pixel-spec.md](pixel-spec.md) 实现并与功能层接通；功能接口持续补齐。UI 自动化验收与逐像素比对结果以实测为准，本文档不宣称视觉验收通过。

## 结构

```
Package.swift
Sources/MacXterm/
  main.swift              无参数进入原生 GUI；子命令 about / decode / import / export / list / recent / touch / credential / rdp 走 CLI
  RDPCertificateAlert.swift  RDP 证书校验失败时的 macOS 原生提示
  UI/
    MXAppDelegate.swift          App 委托与屏幕顶部菜单
    MXMainWindowController.swift 主窗口、工具栏/侧栏/状态栏布局与功能层连接
    MXTheme.swift                深色基准、深浅色 token 与像素度量
    MXAssets.swift               脱敏 sprite 资源加载
    MXTabStripView.swift         标签栏、快速连接、主页/新建按钮
    MXSessionTreeView.swift      会话树、筛选与双击激活
    MXHomeView.swift             主页、最近会话与搜索
    MXTerminalView.swift         终端渲染、键盘/鼠标/滚轮输入与 resize
    MXTerminalSplitView.swift    嵌套分屏布局与窗格路由
    MXSFTPPanelView.swift        侧栏 SFTP 本地文件浏览
    MXStatusBarView.swift        底部状态与详情
  Core/
    Session.swift         会话模型（SessionPath 主键、ConnectionParams）
    BookmarkCodec.swift   格式 A/B/C 编解码（类型码 109/91/128/105）
    IniDocument.swift     INI 字节保真解析（GBK / BOM / CRLF）
    SessionStore.swift    TSV 存储（逐行容错、options 转义）
    SessionService.swift  导入/导出/会话树/最近使用/凭据衔接
    Credentials/
      CredentialStore.swift 凭据存储：KeychainCredentialStore（钥匙串）/ MemoryCredentialStore
    Connection/
      ConnectionStateMachine.swift 连接状态机 + 指数退避 + ConnectionManager 重连执行器
    PtySession.swift      macOS 原生 PTY（forkpty + exec、TERM、NSPasteboard 剪贴板）
    TermScreen.swift      VT/ANSI 屏幕模型（16/256/真彩、scrollback、备用屏、鼠标、滚动区域、OSC 52）
    SftpClient.swift      SFTP 协议抽象 + 本地文件浏览 + 远程 SFTP 客户端
    SFTP/
      SFTPProtocol.swift   SFTP v3 编解码（帧/包/属性/状态码）
      SFTPClientHandler.swift SSH 子通道上的 SFTP 帧收发与请求响应匹配
    SSH/
      SSHConfig.swift      SSH 配置模型（认证方式、连接参数衔接）
      SSHConnection.swift  SSH 连接（NIOSSH 握手、主机密钥校验、超时）
      SSHSession.swift     SSH shell 会话（PTY、输入、输出/退出回调、resize）
      OpenSSHKey.swift     OpenSSH 私钥解析（Ed25519 / ECDSA）
    Tabs/TabManager.swift 多标签、嵌套分屏、定向与批量输入
    Desktop/              VNC 帧缓冲与远程桌面书签参数（含 RDP 协商与证书策略）
    Forwarding/           系统 OpenSSH 转发进程
    Serial/               串口配置与双向读写
    ZModem/               lrzsz 字节流适配
    TerminalMacro.swift   显式录制与定向回放
  Resources/Assets/       像素级复刻用 sprite 与满幅应用图标（已脱敏）
Tests/MacXtermTests/     功能测试（codec / INI / store / service / 终端 / SSH 配置 / 私钥解析 / SFTP 协议 / 凭据 / 连接状态机）
scripts/bundle-app.py     将 MacXterm 与 FreeRDP 及其依赖打包成独立 .app
pixel-spec.md             从截图实测反推的像素规格
```

## 构建与运行（在 macOS 上）

```bash
cd MacXterm
swift build
swift test
```

打包成自带 FreeRDP 3 的 `MacXterm.app`（无需单独安装 FreeRDP）：

```bash
python3 scripts/bundle-app.py --freerdp-prefix "$(brew --prefix freerdp)" --app build/MacXterm.app
```

脚本同时把 `Artwork/MacXterm.icns` 复制进 `Contents/Resources` 并在 `Info.plist` 设置 `CFBundleIconFile`，应用启动时使用满幅 `Assets/appicon.png` 设置 `NSApp.applicationIconImage`（Dock/About 不套系统圆角底板）；递归收集 `sdl-freerdp` 的动态库依赖，改写为 `@loader_path` 相对引用并做 ad-hoc 签名；应用启动时优先使用 `Contents/Resources/FreeRDP/bin` 中的内置客户端，找不到时才回退到 `/opt/homebrew/bin` 和 `/usr/local/bin`。内置客户端存在但依赖损坏时不会自动回退，需要重新打包。脚本同时把 SwiftPM 资源包（`MacXterm_MacXterm.bundle`、`swift-crypto_Crypto.bundle`、`swift-nio_NIOPosix.bundle` 等）复制到 `Contents/Resources`；缺少 `MacXterm_MacXterm.bundle` 时直接报错，避免打包后的 App 启动即因 `Bundle.module` 找不到资源而崩溃。

发布前可运行 `python3 scripts/check-release.py build/MacXterm.app` 做架构/签名/公证自检；当前本机产物是 arm64 ad-hoc 签名，正式 Developer ID、公证与 Universal 尚未完成。Universal 构建脚本为 `scripts/build-universal.sh`，需要同时含 arm64 与 x86_64 的 FreeRDP 构建（本机 Homebrew FreeRDP 3.35.0 bottle 仅 arm64_tahoe，脚本会明确拒绝而非产出不完整的“Universal”包）。CI 工作流在 `.github/workflows/ci.yml`：macOS 上 `swift build` 后运行仓库内兼容驱动 `scripts/run-xctest-compat.py`，该驱动适用于仅有 Command Line Tools 的环境，托管 CI 尚未在本机验证。

SSH 配置预检：`MacXterm ssh-config <隔离配置路径> --check` 只读输出最终目标、ProxyJump 跳链、严格 known_hosts 目标与被忽略的危险指令摘要。系统 SSH 使用 `MACXTERM_SSH_CONFIG` 时按跳板顺序逐次确认主机密钥，后续主机通过已确认的跳板取密钥，失败不回退直连。请为每个跳板显式配置 `IdentityFile`，或使用获授权的 agent；隧道需用 `/usr/sbin/lsof` 核实监听进程。纯 Swift 连接会在状态栏提示该配置未被使用。

「工具 → 最近传输」可查看 SFTP 上传、下载和 ZModem 记录。失败或取消的 SFTP 任务仅能在原连接上重试；重新连接后请重新发起传输。下载未完成时不提供 Finder 定位，避免误选旧文件。

隔离验证 `MACXTERM_SSH_CONFIG`（只使用 `/tmp` 临时 HOME、临时密钥、两个回环 sshd，不触碰用户真实 `~/.ssh/config`、known_hosts 或凭据）：

```bash
python3 scripts/verify-ssh-config-optin.py
python3 scripts/verify-ssh-config-optin.py --keep-running  # 手动 App 试连时保留夹具与 sshd
```

脚本会生成包含危险指令（会被白名单忽略）与别名式 `ProxyJump user@bastion` 的 `ssh_config.isolated`，导出 `MACXTERM_SSH_CONFIG` 后运行全套测试并自动清理。若要在 App 中手动试连 `final.test`，请加 `--keep-running` 保留临时配置与两个回环 sshd，再把打印的 `MACXTERM_SSH_CONFIG` 路径设入 App 环境；结束后按脚本打印的命令停止 sshd 并删除临时目录。注意 `ssh_config.isolated` 故意包含危险指令以验证白名单忽略，不要用系统 `/usr/bin/ssh -F` 直接读取它；应由 MacXterm 的 opt-in 解析生成临时 `-F`。

直接打开 `build/MacXterm.app`（或 Finder 双击）即可启动原生主界面；用 SwiftPM 运行时，无参数进入 GUI，带子命令仍为 CLI：

```bash
open build/MacXterm.app
swift run MacXterm              # 无参数 → 原生主界面
swift run MacXterm list         # 带子命令 → CLI
```

## 原生主界面

入口为 `main.swift` → `MXAppDelegate` → `MXMainWindowController`，会话存储沿用 `MACXTERM_HOME`（默认 `~/.macxterm/sessions.tsv`）。

- **视觉基准**：按 `pixel-spec.md` 以深色为基准，`MXTheme`/`MXPalette` 提供 `dark`/`light` 两套 token；应用菜单「切换深浅色主题」或 ⌘T 切换，终端画布保持深色，终端字体优先 SF Mono。
- **macOS 适配**：`titleVisibility = .hidden`、`titlebarAppearsTransparent = true`、`.fullSizeContentView`，工具栏顶部预留 `titlebarReserve = 28` px 给左上交通灯；不自绘 Windows 式菜单行，改用屏幕顶部 App 菜单；侧栏与 SFTP 列表采用系统 overlay 滚动条；UI 使用系统字体。
- **工具栏与标签栏**：工具栏含新建终端、导入/导出、快速连接、分屏、主题切换、宏、多重执行、转发、串口与关于；标签栏提供快速连接输入框（`user@host`）、主页与新建终端按钮、标签切换，以及每个标签独立的关闭按钮（×）。
- **会话树与主页**：会话树按 `SessionPath` 分组、支持筛选、单击显示地址与双击激活；主页展示最近 9 个会话、搜索框和「新建本地终端」「快速连接 / 导入会话」入口。
- **终端与分屏**：`MXTerminalView` 渲染 `TermScreen`（16/256/真彩色、粗体、下划线、光标；CJK 与组合 emoji 按两列宽字符绘制，✓、❤ 等文本呈现符号按一列、带 VS16 时按两列；`feed(Data)` 跨块流式解码 UTF-8 并在非法序列处保留后续 ESC/ASCII；宽度来自生成的 Unicode 16.0.0 `Emoji_Presentation` / `East_Asian_Width` 表，`scripts/generate-width-table.py` 可离线重生成并用 `--check` 校验），处理键盘控制序列、鼠标选区拖动与 ⌘C 复制、鼠标按下与滚轮，布局变化时回调 resize；终端输出流出现 ZMODEM 引导头（`**\x18B00`/`**\x18B01`）时自动暂停渲染并接管传输（见「其他连接和传输接口」）；`MXTerminalSplitView` 按 `TabManager` 的 `PaneLayout` 排布嵌套分屏，支持水平（⌘D）与垂直（⇧⌘D）分屏。
- **侧栏 SFTP 与状态栏**：SFTP 面板支持本地浏览（`LocalSftpClient`）与远程连接（`RemoteSftpClient`），按会话主键从钥匙串取密码；Ed25519/ECDSA/RSA 明文私钥、bcrypt（aes128/192/256-ctr 与 aes128/192/256-cbc）加密私钥与勾选「使用 ssh-agent」的认证均走纯 Swift NIOSSH；仅纯 Swift 尚未实现的 chacha20-poly1305@openssh.com 带口令时经系统 `/usr/bin/ssh` 回退（同样先弹窗确认主机密钥指纹；只确认并信任首选的一个主机密钥，pinned 也必须命中该首选密钥，未确认的其他主机密钥不会写入临时 known_hosts）。远程支持列目录、上传、下载、新建目录、重命名、删除，目录上传/下载递归逐文件传输并跳过符号链接（不跟随，状态栏提示跳过数量），提供取消按钮与连接/空闲超时重试。下载写 `<目标>.macxterm-part`、上传写 `<远端>.macxterm-part`，已有普通临时文件且其大小小于待传文件时从偏移续传；临时文件大于等于待传文件时删除重写，临时文件路径是目录、符号链接或其他非普通文件时拒绝且不删除。完成后优先用 `posix-rename@openssh.com` 原子替换；服务端不支持该扩展时退回标准 RENAME：目标不存在直接成功，目标已存在则先把旧文件改名为随机备份、替换成功后删除备份、失败则回滚恢复旧文件（回退路径非原子，但不会先删除旧目标）；失败或取消默认清理临时文件，`SftpPartialPolicy.keepForResume` 可保留供下次续传；下次续传前会重新核对大小与类型，不符则重写或拒绝。底部状态栏左侧显示状态文本，右侧显示终端尺寸、会话数与当前主题。
- **连接范围**：本地终端会话经 `TabManager` 创建，SSH 由 `MXSSHReconnectController` 接入 `ConnectionManager` 自动退避重连，首次主机密钥以原生 `NSAlert` 显示 SHA-256 指纹供确认（指纹在当前会话内缓存）；RDP 由 `RDPClient` 与 `RDPCertificateAlert` 处理证书提示。SSH 终端认证默认走纯 Swift NIOSSH：密码、Ed25519/ECDSA（P-256/384/521）、RSA 明文私钥、bcrypt（aes128/192/256-ctr 与 aes128/192/256-cbc）加密的 Ed25519/ECDSA/RSA 私钥、ssh-agent（RSA/Ed25519/ECDSA）均已支持；会话无密码与私钥且检测到 `SSH_AUTH_SOCK` 时自动使用 ssh-agent，或用会话选项 `macxterm.ssh.agent=1`。ssh-agent 签名由 `SSHAgentSigner` 在专用后台串行队列执行，不阻塞 NIO 事件循环，默认 12 秒超时，超时/取消/连接关闭都会安全回收。为接入自定义签名器，`Vendor/swift-nio-ssh` 是 0.15.5 的本地副本（认证签名相关文件新增自定义公钥同步/异步签名入口）；`OpenSSHKey`/`OpenSSHBcrypt` 实现 bcrypt_pbkdf 与 AES-CTR/CBC 解密。仅纯 Swift 尚未实现的 chacha20-poly1305@openssh.com 带口令时仍回退系统 `/usr/bin/ssh`（`SystemSSHSession`，交互 PTY）：主机密钥由 `ssh-keyscan` 获取、原生弹窗确认 SHA-256 指纹后写入 0600 临时 known_hosts（`StrictHostKeyChecking=yes`，不读用户 known_hosts；默认 `-F /dev/null`，仅 `MACXTERM_SSH_CONFIG` opt-in 时按白名单解析并生成临时 `-F` 配置支持 ProxyJump），结束即删除；口令只经一次性 AF_UNIX askpass socket 传递，不进参数、环境变量值、日志或普通文件。VNC 图形显示、宏录制/回放、多重执行、SSH 转发、串口与 ZModem 由 `MXLongTailActions` 提供面板入口，具体覆盖范围见 `HANDOFF.md`。
- **快捷键**（屏幕顶部菜单）：⌘N 新建本地终端、⌘I 导入会话、⌘E 导出会话、⌘K 快速连接、⌘H 主页、⌘D 水平分屏、⇧⌘D 垂直分屏、⌘W 关闭当前标签、⌘T 切换主题、⌘M 宏录制与回放、⌘Q 退出；终端内鼠标拖拽选区后 ⌘C 复制、⌘V 粘贴剪贴板文本，文本框的复制粘贴走 macOS 系统响应链。

## CLI 用法

```bash
swift run MacXterm about
swift run MacXterm decode '#109#0%10.0.0.1%22%user%...'
swift run MacXterm import /path/to/MobaXterm.ini
swift run MacXterm list
swift run MacXterm export out.ini --template /path/to/MobaXterm.ini
swift run MacXterm touch 'Bookmarks\Demo'          # 记录最近使用
swift run MacXterm recent 10                        # 最近使用列表
printf '%s' 'password' | swift run MacXterm credential set-password 'Bookmarks\Demo'
swift run MacXterm credential status 'Bookmarks\Demo'
swift run MacXterm credential delete 'Bookmarks\Demo'  # 删除会话及其钥匙串凭据
# 隔离会话目录：设置环境变量 MACXTERM_HOME=/some/dir
```

## 终端和远程桌面接口

- `TabManager` 在主线程创建和切换本地 PTY 标签，`split` 支持水平、垂直嵌套。`sessionPath` 是每个标签独立的绑定信息，不自动发起 SSH。`write(_:to:)` 只发送到指定 UUID 或 UUID 集合，返回值表示已提交，不代表命令执行成功。
- `MacroRecorder.start()` 后显式调用 `record(_:sensitive:)`，`stop()` 返回可编码的 `TerminalMacro`。`play(in:paneID:)` 按原间隔回放到固定窗格，支持取消。只回放可信内容；调用方必须标记敏感输入，录制器不会自行识别密码。
- `DesktopEndpoint(bookmark:)` 解析 VNC / RDP 书签。`VNCClient(endpoint:trustedRootDER:tlsPassword:)` 默认要求先建立 TLS 并校验服务器证书（系统根或单独指定的根，不做回退），再走 VNC 口令认证与 RFB 3.8 帧更新（编码协商顺序 Tight(7)、Tight PNG(-260)、ZRLE(16)、Hextile(5)、CopyRect(1)、Raw(0)，服务器可任选；Tight 支持 Basic/Fill/JPEG/Palette/Gradient 与 PNG（0x0A PNG 签名）；仅保证 32bpp depth24 true-color；持久 zlib 流优先延续现有流，仅当流已结束或延续失败且输入确为带头流时重建；Tight JPEG 解码前检查源像素尺寸，默认上限 24,000,000 像素、单边 8192、每轴不超过目标矩形的 8 倍，超限抛 `DesktopError.invalidFrame`）；口令最长 8 个 ASCII 字节，只在已认证的 TLS 连接收到认证挑战后读取。认证失败或被拒绝后不能复用客户端。`allowUnencryptedNone` 是单独的安全例外，仅供可信隧道或本地诊断。`connect()`、`nextFrame()` 在后台串行调用，给出 RGBA/CGImage 帧，支持键鼠输入。非标准 TLS 端口或 TLS 代理地址保护方式需由调用方明确选择，当前不自动嵌入代理，也不是标准 VeNCrypt。
`SessionService.secureVNC(for:credentials:trustedRootDER:)` 和 `startRDP(for:credentials:executable:)` 以精确的会话路径读取密码。VNC 已在隔离的本机 TLS/RFB 端点通过 TLS 1.2 握手（钉扎根）、口令认证、ServerInit、2×2 首帧像素和键鼠消息的逐字节复验；高级编码（Tight/ZRLE/Hextile/CopyRect）与滚轮（按钮 4/5/6/7，含水平滚轮）由 `VNCEncodingTests` 25 项（含持久 raw deflate 后续块以合法 zlib 头两字节开头不被误重置、超大 JPEG 源尺寸拒绝等）与本机回环 RFB 夹具逐帧验证；真实 NSWindow harness 已通过本地回环 RFB 验证 Tight/ZRLE/Hextile 渲染与滚轮，并修复了翻转视图中帧上下颠倒的问题（`respectFlipped: true`）；不受信证书、错误钉扎、主机名不符、TLS 1.1、明文 TCP 和仅 None 的服务器均被拒绝且不读取口令。未对接真实 VNC 服务器或桌面。

RDP 使用独立的 FreeRDP 3 客户端，强制 NLA。用户名通过 `/u:` 传入，密码只通过标准输入传递，不进参数或临时文件。进程启动或正常退出不代表登录成功。

### RDP 证书提示

使用上面打包的 `MacXterm.app` 时已内置 FreeRDP 3；若直接运行 SwiftPM 可执行文件，则需本机安装 FreeRDP 3。用 `list` 查看已导入的 RDP 会话，确保会话有用户名和钥匙串密码，再运行：

```bash
swift run MacXterm rdp 'Bookmarks\Demo'
```

程序先协商 RDP（X.224 / NLA），再用 TLS 读取证书。受信时走 FreeRDP 严格校验；无法取得证书时停止连接，即使已有例外也不跳过探测。若证书未通过 macOS 校验且没有匹配的例外，会显示原生 `NSAlert`，列出服务器和端口、证书名称、可复制的 SHA-256 指纹以及失败原因。

- **取消**（默认，回车或 Esc）：不读取密码、不启动 FreeRDP，也不保存例外。
- **跳过并记住**：仅在与管理员核对完整指纹后选择。例外只适用于该主机、端口和证书的 SHA-256 指纹。FreeRDP 连接时使用 `/cert:deny,fingerprint:sha256:<指纹>`，不再忽略所有证书错误。更换为另一张不受信的证书时需要重新确认。

AppKit 调用方可直接复用弹窗，并在会话期间持有返回的客户端：

```swift
let client = try await service.startRDP(for: path, credentials: credentials,
                                        certificatePrompt: RDPCertificateAlert.prompt)
```

例外文件位于 `~/.macxterm/rdp-certificate-exceptions.json`（可用 `MACXTERM_HOME` 更换目录），权限 0600，只保存主机、端口、指纹和时间。调用 `try RDPCertificateExceptions().reset(host: "10.0.0.1", port: 3389)` 可清除单个例外。同步 `startRDP(for:credentials:executable:)` 始终使用 `/cert:deny`，不读取例外或弹窗。FreeRDP 独立校验证书，macOS 的探测通过不保证 FreeRDP 一定接受。设置 `MACXTERM_TEST_FREERDP_BIN` 指向客户端可运行本地失败路径测试（默认跳过）。

### 其他连接和传输接口

- `SSHForwardingSession` 启动独立的系统 SSH 进程，支持本地、远程和动态 SOCKS 转发。要求主机密钥已受信、可非交互公钥登录，监听请求限定回环地址；远端绑定仍受服务端配置控制。持有对象维持进程，`stop()` 停止。进程存活不代表转发就绪。
- `SerialPort` 默认 115200、8N1、无流控。接收回调运行在后台队列，非阻塞写入返回字节数，未写部分需重试。等待 `onClose` 后再打开同一设备。
- **本轮功能完善与边界**：VNC Tight JPEG 按 EXIF 5–8 实际旋转像素、Tight PNG（0x0A PNG 签名）支持解码并复用源尺寸上限，Raw/Hextile/ZRLE 支持 16bpp RGB565 等真彩像素格式（Tight 高级编码仍限协商的 32bpp depth24）；SSH 通过 `SSHAgentSignState` 在状态栏显示等待 ssh-agent 签名并提供“取消等待”，加密私钥使用系统 ssh 时显示回退说明；SFTP 续传前核对临时片段前缀内容（不宣称整文件校验），不一致则从头重传，RENAME 回滚失败时提示备份路径；ZModem 等待提示 `rz (lrz) waiting to receive.` 在渲染与回放路径统一剥离陈旧 `%` 并补换行。3DES-CBC 与 AES-GCM 加密私钥已纯 Swift 支持（仅 ChaCha20-Poly1305 回退系统 ssh）；默认不读取用户 `~/.ssh/config`，显式设置 `MACXTERM_SSH_CONFIG` 后按白名单解析并支持 ProxyJump、ZModem 串口自动接管已接入（默认关闭，需在串口面板显式勾选“启用 ZModem 自动接管”，在串口面板选择发送文件，仅授权当前串口通道一次，关闭即撤销；无物理串口硬件，收发以 PTY + 真实 lrzsz 验证）。

- `ZModemTransfer` 依赖 `brew install lrzsz` 和 macOS `sandbox-exec`。在独立工作线程分别调用 `writeFromPeer`、`readForPeer` 传递原始字节；输出读尽后调用 `finish()`。接收目录需支持硬链接，不覆盖同名文件。手工十六进制中继面板保留；终端流自动接管：`ZModemStreamRouter` 跨分块识别 `**\x18B00`（本地接收）/`**\x18B01`（本地发送），`ZModemAutoSession` 用独立读写队列驱动 lrzsz，`MXTerminalView` 在接管期间暂停渲染与远端键盘输入，结束后恢复并提示结果。结束/失败/取消/断线后进入尾包过滤窗（默认静默 0.6 秒、最长 1.5 秒，`ZModemTailFilter`）：吞掉迟到的 ZFIN/ZACK 等十六进制与二进制控制帧、裸 `**0800000000022d`、`OO` 与连续 CAN，不入终端也不污染 shell 输入；普通终端文本立即显示，新引导头照常开始新会话。自动接管期间入站扫描对端 ZFIN（可跨块、要求完整 CR/LF/0x8a 尾随），出站尾帧闸门（`ZModemOutboundTailGate.swift`）在接收方向只放行首个完整 ZFIN 应答、发送方向只放行首个 `OO`，丢弃 lrzsz 连发的其余收尾帧，避免远端 shell 恢复 tty 后把尾帧当命令写入输入/历史；对端 ZFIN 后到达的提示符/迟到尾包镜像缓存，会话结束时剥离纯协议尾控制并经尾包窗口回放，提示符无需按键立即可见，对端已结束后的取消/teardown 不再向 tty 发 CAN。取消/断线序列为 10 个 CAN（lrzsz 会忽略 5 个 CAN），断线宽限 0.4 秒排空；SSH 退出/断开、本地 PTY 退出（`ZModemTransportWatchdog` 每 50ms 观察）与视图移除都会取消引擎并回收。`ZModemAutoSession` 至多每 0.1 秒汇总字节进度，`MXTerminalView.zModemStatusText/zModemProgressText/zModemBytesSent/zModemBytesReceived` 与状态栏显示**以文件为中心**的主方向进度（接收显示已接收字节/完成后的文件名，发送显示已发送字节与文件大小百分比），不再在终端画布上覆盖悬浮横幅；完成状态提供 `zModemSummary`，状态栏提供“在 Finder 中显示/显示发送文件”入口。`ZModemKnownOutput` 仅对已知 lrzsz `rz (lrz) waiting to receive.` 无换行提示做精确清洗，其他服务器输出原样保留。默认接收目录为 `MACXTERM_ZMODEM_DIR`（非空绝对路径）或 `~/Downloads/MacXterm ZModem`（新建/收紧 0700，拒绝符号链接与受保护路径，同名报错不覆盖）；工具查找顺序 `MACXTERM_LRZSZ_BIN`（目录或直接文件，realpath 校验）→ `/opt/homebrew/bin` → `/usr/local/bin` → `PATH`。ZModem 发送授权已收紧为**按终端窗格、限期（默认 300 秒）、一次性消费**：面板「选择…」只在当前活动窗格上授权该本地文件（`ZModemSendSourceStore.authorize`），分屏/其他标签/其他主机不会取得该授权；远端 B01 到达时若该窗格无有效授权，只产生 `ZModemSendRequest` 并弹窗列出文件、大小与目标主机，选择“允许一次”才转为一次性授权并重放引导头，拒绝则回写 CAN 且不启动引擎。引擎成功启动后授权即消费，面板关闭、SSH 断线/退出、关闭标签或分屏都会撤销该窗格授权与待确认请求。本地 PTY 写入改为原始字节通道（`PtySession.write(data:)`/`TabManager.write(data:to:)`），不再经 `String(decoding:)` 破坏二进制。自动接管覆盖本地 PTY 与 SSH 终端；串口面板（独立 `MXSerialPanelController`）未接入。设置 `LRZSZ_TEST_BIN="$(brew --prefix lrzsz)/bin"` 可启用真实收发测试（`ZModemAutoTests` 41 项：路由、尾包过滤、视图级假引擎、真实 lrzsz 本地自动收发 300000/180000 字节、同名保护、取消清理；`ZModemTailPolicyTests` 5 项：扫描器任意分块/完整双尾随、出站闸门单帧放行与异常残片丢弃；`ZModemLocalTerminalTests` 4 项需真实 lrzsz：真实本地 PTY+隔离 zsh 下 3 MiB 接收、同一会话连续第二次接收、同名冲突失败、600 KB 注入来源发送，逐字节校验写回 PTY 的引擎帧、输入前可见提示符、后续命令输出、隔离 `.zsh_history` 只含真实输入；隔离 sshd 交互式压测连续两次 36/36 共 72/72：接收 9/9、发送 6/6、同名保护 7/7、取消 6/6、断线 3/3、远端一次性命令关闭 5/5）。物理串口验收另用 `MACXTERM_SERIAL_CONFIRM=TX_RX_LOOPBACK` 和 `MACXTERM_SERIAL_DEVICE=/dev/cu.<已确认回环端口>`，未确认设备时跳过；本机只发现调试控制台、蓝牙及一个未识别节点，未打开物理设备。
转发实测：在 macOS 上用临时 `sshd`、临时公钥和独立 `known_hosts`，设置 `MACXTERM_TEST_SSH_FORWARDING=1` 运行 `ForwardingIntegrationTests.testLoopbackForwarding`。测试验证本地、远程及动态 SOCKS 回环字节和停止回收，不改用户 SSH 配置。

## 说明

- 会话数据格式来自 `pixel-spec.md` 与静态逆向；未知字段原样保留，不猜语义。
- 导出保真：有原始串时按原布局重建，只覆盖 host/port/user；无原始串时用实测模板。
- 会话串样例均已脱敏（不含真实 IP、用户名、密钥）。
- 凭据：密码/私钥口令只存 macOS 钥匙串（`KeychainCredentialStore`），TSV/INI 仅含主机、端口、用户、分组、lastUsed 等非敏感字段；`credential` 命令的秘密只从 stdin 读取、不打印。
- SSH 连接层基于 SwiftNIO SSH（`Vendor/swift-nio-ssh`，0.15.5 本地副本，认证签名相关文件新增自定义公钥同步/异步签名入口）：密码、Ed25519/ECDSA/RSA 明文私钥、bcrypt（aes128/192/256-ctr、aes128/192/256-cbc）加密的 Ed25519/ECDSA/RSA 私钥、ssh-agent（RSA/Ed25519/ECDSA）均走纯 Swift NIOSSH；ssh-agent 认证使用异步签名入口，事件循环不被阻塞。纯 Swift 尚未实现的 chacha20-poly1305@openssh.com 带口令时由 `SystemSSHSession` 调用系统 `/usr/bin/ssh` 完成认证与交互会话（主机密钥确认、临时 known_hosts、askpass 一次性 socket 见上）；错误口令不回退。端口转发另用系统 OpenSSH。
- 终端：`TermScreen` 支持 256 色/真彩色、scrollback、备用屏、滚动区域与鼠标模式（1000/1002/1003/1006/1015）编码；`PtySession` resize 发 SIGWINCH、提供系统剪贴板读写；已用真实 shell 验证 ls/vim/top。
- SFTP：`RemoteSftpClient` 通过 NIOSSH 打开 `sftp` 子系统（已支持 AES-CTR/CBC 的 bcrypt 私钥、RSA 私钥与 ssh-agent 均走纯 Swift NIOSSH；仅纯 Swift 尚未实现的加密算法带口令时改为 `/usr/bin/ssh -s <host> sftp` 子进程上的 `SystemSSHSftpTransport`，同一套 SFTP v3 编解码与操作层）；已实现 listDirectory/download/upload/createDirectory/remove/rename（SFTP v3，32KB 分块 + 进度回调）、符号链接识别与跳过、`.macxterm-part` 续传（仅接受普通且小于待传文件的临时文件）、优先 `posix-rename@openssh.com` 的原子替换与标准 RENAME 的备份-回滚回退、失败/取消清理策略；等待槽按请求独立登记，连接状态与 NIO 对象由锁保护。`LocalSftpClient` 用于本地侧浏览。`.macxterm-part` 与 `.macxterm-backup-*` 是保留的临时/备份后缀：同名既有普通 `.macxterm-part` 会被当作续传片段续写或清理，请勿用它存放其他数据；目录或符号链接形式的同名路径会被拒绝且不删除。
