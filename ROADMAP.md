# MacXterm 后续功能路线图（ROADMAP）

> 供接手 Agent 按顺序执行。先读 `HANDOFF.md`（项目背景、格式研究结论、约束），再按本文档逐阶段完成。
> 每阶段完成标准 = 该阶段"验收"全部通过 + 提交推送。

## 全局约束（每阶段都必须遵守）

1. **只做 Swift/macOS**，不恢复 Windows/Rust/Tauri 任何东西。
2. **界面范围**：主界面已按 `pixel-spec.md` 在 `Sources/MacXterm/UI/` 实现并接入功能层（深色基准 + 深浅色 token、原生标题栏交通灯留白、屏幕顶部菜单、overlay 滚动条）。继续补齐界面时须逐项核对实际代码，未接入的能力如实标注，不把功能层可用当作 UI 已完成。
3. **脱敏**：代码/测试/文档/回复中不得出现真实主机名、IP、用户名、私钥路径、密文。样例一律 `10.0.0.1`、`user`、`root`。
4. **不伪造完成度**：没接完的如实标注；没跑通的测试如实说明。
5. **中文交流**：思考与回复全程中文。
6. **Git 规范**：每阶段一个提交，message 用中文，完成后 `git push origin main`。

---

## P0：编译验证与修错（最先做）

**目标**：全部代码在 macOS 上 `swift build` 与 `swift test` 通过。

**步骤**：
1. `git clone https://github.com/small32/MacXterm.git && cd MacXterm`
2. `swift build`，逐个修编译错误。已知风险点（HANDOFF.md 第 5 节）：
   - `PtySession.swift` 中 `_ = POSIXError(...)` 的构造写法可能不对
   - `openpty` / `TIOCSCTTY` 在 Darwin 模块的可用性
   - `TermScreen.swift` 中 `trimmingTrailingWhitespace` 扩展写法
3. `swift test`，修测试失败（测试逻辑本身是对的，失败多半是实现 bug）。
4. 提交推送。

**验收**：`swift build` 零错误；`swift test` 全部通过（5 个测试文件：codec / INI / store / service / 终端）。

---

## P1：SSH 连接层

**目标**：能建立 SSH 连接、完成认证、打开远程 shell 会话。

**库选型**：默认 **SwiftNIO SSH**（纯 Swift，无系统依赖）。如用户另行指定 libssh2 则从用户。

**步骤**：
1. `Package.swift` 添加依赖：`https://github.com/apple/swift-nio-ssh.git`
2. 新建 `Sources/MacXterm/Core/SSH/`：
   - `SSHConfig.swift`：host/port/user/认证方式（密码、私钥路径、agent）——与 `ConnectionParams` 衔接
   - `SSHConnection.swift`：连接管理（握手、重连、超时）
   - `SSHSession.swift`：打开 shell 子系统、写输入、读输出、退出回调
3. 私钥支持：OpenSSH 格式私钥文件路径解析（不硬编码任何真实路径）。
4. 单元测试：配置编解码、认证参数模型；连接测试用本地 sshd 或跳过（标注"需真实环境验证"）。
5. 提交推送。

**验收**：编译通过；单元测试通过；`SSHSession` 接口可被 UI 直接调用（启动/输入/输出/退出四回调）。

**状态：已完成**（`ssh-nio-ssh` 0.15.5，本地副本 `Vendor/swift-nio-ssh` 仅新增自定义公钥签名入口；纯 Swift 已支持密码、Ed25519/ECDSA/RSA 明文、bcrypt aes256-ctr 加密私钥与 ssh-agent，其他 bcrypt 加密算法回退系统 ssh）。实现要点与遗留：见 `HANDOFF.md` 第 5 节。

---

## P2：SFTP 远程传输

**目标**：`RemoteSftpClient` 真实可用（当前所有方法抛"待传输层接入"）。

**步骤**：
1. 基于 P1 的 SSH 连接打开 sftp 子系统。
2. 实现 `listDirectory` / `download` / `upload` / `createDirectory` / `remove` / `rename`，进度回调接 `SftpClientProtocol` 已有签名。
3. 大文件分块传输 + 进度上报。
4. 测试：协议包构造单测；真实传输需用户环境验证（如实标注）。
5. 提交推送。

**验收**：`RemoteSftpClient` 不再抛"待接入"；本地侧 `LocalSftpClient` 回归测试仍通过。

**状态：已完成**。基于 P1 的 SSH 连接打开 `sftp` 子系统，自己实现了 SFTP v3 协议（`Sources/MacXterm/Core/SFTP/`）；`listDirectory` / `download` / `upload` / `createDirectory` / `remove` / `rename` 均可用，32KB 分块传输并上报进度。已用临时本地 sshd + 真实 `sftp-server` 做端到端验证（连接、列目录、200KB 上传/下载逐字节一致、空文件、重命名、删除、错误路径）。未覆盖：断点续传、大文件超时重试、符号链接解析。

---

## P3：终端交互完善

**目标**：PTY + 终端模型达到可用终端体验。

**步骤**：
1. `TermScreen` 补全：256 色与真彩色（Cell 扩 RGB）、滚动缓冲（scrollback）、鼠标事件解析。
2. `PtySession` 补全：窗口 resize 同步（SIGWINCH）、剪贴板读写（NSPasteboard）。
3. 在 macOS 真实 shell 里验证：ls / vim / top 基本可用。
4. 提交推送。

**验收**：真实 shell 会话可交互；resize 后内容不错位；测试覆盖新增解析分支。

**状态：已完成**。`TermScreen` 支持 16/256/真彩色（`TermColor`，含冒号子参数 SGR）、scrollback（默认 1000 行，`ED 3` 清空）、备用屏（1049/1047/1048）、滚动区域（DECSTBM）、插入/删除行与字符（IL/DL/ICH/DCH/ECH）、光标可见性、鼠标模式（1000/1002/1003/1006/1015）解析与鼠标事件编码（`encodeMouseEvent`）、OSC 52 剪贴板写入回调；并修复了 CRLF 被 Swift 当成单个 Character 导致换行失效的潜伏 bug。`PtySession` 给子进程设置 TERM=xterm-256color / COLORTERM=truecolor，resize 经 TIOCSWINSZ 发送 SIGWINCH（实测 zsh trap 可收到），新增 NSPasteboard 剪贴板读写。真实 shell 验证：ls -G 产生彩色单元、vim 进入/退出备用屏并成功写入文件、top 显示进程表、resize 前后 stty size 正确（30x100 → 40x120）。宽字符/组合 emoji 已由后续补齐（Unicode 16.0.0 生成宽度表）。未覆盖：鼠标悬停未实现、剪贴板仅纯文本。

---

## P4：会话管理与凭据

**目标**：会话持久化、凭据安全存储、连接状态管理。

**步骤**：
1. 凭据进 macOS 钥匙串（Keychain）：密码/私钥 passphrase 不落明文文件。
2. 连接状态机：连接中/已连接/断开/重连（指数退避）。
3. 会话分组排序、最近使用。
4. 与 `SessionStore`/`SessionService` 衔接（TSV 只存非敏感字段）。
5. 提交推送。

**验收**：重启应用后会话还在；凭据不在 TSV/INI 中出现；重连逻辑有单测。

**状态：已完成**。`CredentialStore`（`KeychainCredentialStore` 用 `kSecClassGenericPassword`，`MemoryCredentialStore` 测试用）隔离保存密码/私钥口令，`SessionService` 通过 `setPassword`/`setKeyPassphrase`/`sshConfig(forSession:credentials:)` 衔接 P1；TSV/INI 只含非敏感字段（测试断言明文与 base64 均不出现）。`ConnectionStateMachine`（disconnected/connecting/connected/reconnecting/failed）+ `ConnectionRetryPolicy`（指数退避 1s、2s、4s… 上限 30s，可选抖动）+ `ConnectionManager`（驱动连接尝试、失败自动退避重试、连接丢失触发重连、retryNow、stop 取消）。`Session` 新增 `lastUsed`/`sortOrder` 并持久化到 TSV 第 9/10 列（旧文件兼容），`SessionStore` 提供 `touch`/`recent`/`sortedSessions(by:)`（path/name/lastUsed/group/custom）/`grouped`；CLI 新增 `recent`、`touch`、`credential set-password|set-passphrase|delete|status`（秘密只从 stdin 读、不打印），并支持 `MACXTERM_HOME` 隔离目录。全量 97 个单元测试通过；CLI 隔离目录端到端验证导入→touch→新进程 recent 仍在→钥匙串保存/查询/删除→TSV 无明文→钥匙串项已删。未覆盖：真实 SSH 连接上的自动重连集成、钥匙串访问提示/生物识别。

---

## P5：多标签 / 分屏（功能层）

**目标**：多个终端实例并行管理。

**步骤**：
1. `TabManager`：多 PTY 实例生命周期管理（创建/关闭/切换）。
2. 分屏模型：容器布局（水平/垂直分割），数据层只管理实例集合，渲染留给 UI。
3. 每个标签独立会话路径绑定。
4. 提交推送。

**验收**：多实例互不干扰；关闭标签正确回收进程；无泄漏（fork 的子进程全部 waitpid）。

**功能层已实现**：`TabManager` 按窗格 UUID 管理本地 PTY，每个标签独立绑定 `SessionPath`。实测嵌套分屏、定向写入、关闭折叠、自然退出和并发关闭，使用 `waitpid` 的 `ECHILD` 核实子进程已回收。

**UI 状态**：主界面已接 `TabManager` 与 `MXTerminalSplitView`，支持新建标签、水平分屏、标签切换、关闭当前标签（⌘W）与按窗格 UUID 路由输入/resize；支持水平（⌘D）与垂直（⇧⌘D）分屏、标签关闭按钮；UI 兼容测试 35 项通过，真实 GUI 已验证本地终端输入回显、选区复制、宽字符与垂直分屏。SFTP 面板新增「使用 ssh-agent」复选框，布局由 UI 兼容测试断言。

---

## P6：RDP / VNC

**目标**：远程桌面连接能力（会话格式已支持类型码 91/128）。

**步骤**：
1. **先做 VNC**（协议简单）：RFC 6143 基础实现或接 libvncclient。
2. RDP 协议极复杂：**不手写完整协议栈**；评估接 FreeRDP（C 库）或调用系统能力，如实向用户说明取舍。
3. 连接参数模型对接 `BookmarkRecord`（91/128 布局字段）。
4. 提交推送。

**验收**：VNC 可连接显示；RDP 方案有明确结论（自研/接库/暂缓），不谎称完成。

**结果**：91/128 书签接入 `DesktopEndpoint`。VNC 支持 RFB 3.8 帧更新（编码协商顺序 Tight(7)、Tight PNG(-260)、ZRLE(16)、Hextile(5)、CopyRect(1)、Raw(0)，均可解码；Tight 支持 Basic/Fill/JPEG/Palette/Gradient，支持 Tight PNG（0x0A PNG 签名））、RGBA/CGImage、键鼠消息与滚轮（按钮 4/5/6/7，含水平滚轮）；仅保证 32bpp depth24 true-color；高级编码由独立解码测试与本机回环 RFB 夹具验证，未对接真实 VNC 服务器；默认 TLS-first + 服务器证书验证 + VNC 口令认证（仅 ASCII 1–8 字节）。指定的独立根证书或系统信任二选一，不做明文降级。兼容要求采用外部 TLS 代理或隧道；标准无 TLS 的 None 仍仅可通过显式 `allowUnencryptedNone` 用于本地试验。独立复验（`/tmp/vnc-interop-WeQrpj/reverify.log`，临时材料）：钉扎根证书的 TLS 1.2 握手、VNC 口令认证（响应与独立 DES oracle 一致）、ServerInit、SetPixelFormat、SetEncodings、FramebufferUpdateRequest 与 2×2 首帧像素逐字节通过；不受信证书、错误钉扎、主机名不符、TLS 1.1 服务器、明文 TCP 和仅 None 的服务器均被拒绝，且失败路径不读取口令。复验期间发现并修复了两处回归：口令响应曾先读 SecurityResult 后才写出、None 成功后曾多写孤立字节；另有 CCCrypt 密钥参数传址错误导致 DES 输出偏差，均已修复并重新验证。RDP 以独立 FreeRDP 3 客户端进程接入（参数 /sec:nla、默认 /cert:deny、/from-stdin:force，密码经 stdin），不内嵌或重写协议栈；已用临时解包的 FreeRDP 3.35.0 验证实际回环连接尝试、传输失败报告与主动停止，用户提供的真实 Windows 主机 NLA 认证已在诊断用临时证书接受下验证通过，但未做图形桌面显示验收。默认使用严格校验。`rdp <完整会话路径>` 已接入原生 `NSAlert`：先做 X.224 协商，再用 TLS 获取证书；证书未通过检查时，显示目标、证书名称、SHA-256 指纹与风险，默认取消。仅明确选择“跳过并记住”后，才按主机和端口保存例外并使用 `/cert:ignore`。取消不读取密码。真实 Windows 主机已按此流程验证：证书探测、弹窗确认、NLA 认证与图形桌面显示全部通过。`scripts/bundle-app.py` 将 FreeRDP 及其依赖打包进 `MacXterm.app`（`@loader_path` + ad-hoc 签名），应用优先使用内置客户端，无需用户另行安装 FreeRDP。主界面已通过 `openSession` 发起 RDP 并接入 `RDPCertificateAlert`，VNC 经 `MXLongTailActions.showVNC` 接入图形显示（Tight/ZRLE/Hextile/CopyRect/Raw 编码 + 键鼠与滚轮）。收尾加固：`VNCPersistentZlibStream` 优先延续现有持久流，仅无流、流已结束，或延续失败且输入像 zlib 头时才重建带头流；Tight JPEG 解码前限制源尺寸（默认 ≤ 24,000,000 像素、单边 8192、每轴 ≤ 目标矩形 8 倍，支持 EXIF 旋转显示尺寸）；真实 NSWindow harness 经本地回环 RFB 验证 Tight/ZRLE/Hextile 画面与滚轮，并修复了翻转视图中帧上下颠倒的问题（`respectFlipped: true`）。打包脚本已补齐 SwiftPM 资源包复制（此前 `.app` 缺失 `MacXterm_MacXterm.bundle` 启动崩溃），重新打包后的真实 `MacXterm.app` 主界面、ZModem 自动接管（3 MiB 接收、取消体验）与签名均实测通过。

---

## P7：长尾功能（按需）

- 多重执行（同命令批量下发到多会话）
- SSH 隧道/端口转发（本地转发、远程转发、动态 SOCKS）
- 串口终端
- ZModem 传输
- 宏/脚本录制

**功能层进展**：按用户要求并行实现以上五项。多重执行作用于明确选中的本地窗格；宏录制需显式传入非敏感输入。系统 OpenSSH 三类转发（本地、远程、动态 SOCKS）已在隔离的本机 `sshd` 上完成真实数据往返；错误主机密钥被拒，停止后监听关闭，临时密钥目录已清理，未改用户 SSH 配置。串口使用伪终端验证（20 轮二进制收发与 termios 恢复），本机只枚举到调试控制台、蓝牙及一个未识别节点，无确认的 TX–RX 回环适配器，未打开物理设备；物理回环测试默认跳过，需显式设置设备确认环境变量。ZModem 使用外部 lrzsz，除本机 256 KiB 二进制往返及同名保护外，已通过隔离 `sshd` 实测上传、下载和远端同名冲突保护（临时驱动，仓库仅保留需要 `LRZSZ_TEST_BIN` 的本地真实收发用例）。ZModem 另已实现终端流自动接管：跨块识别 `**\x18B00`/`**\x18B01` 引导头，接管期间暂停终端渲染与远端键盘输入，由独立读写队列驱动 lrzsz，结束后恢复并提示；默认接收目录 `~/Downloads/MacXterm ZModem`（同名不覆盖），发送经可注入 `pendingSendFile`（默认无文件回写 CAN 取消）；覆盖本地 PTY 与 SSH 终端，串口面板默认关闭、需显式勾选启用 ZModem 自动接管；真实 lrzsz 本地自动收发与隔离 sshd 交互式下载/发送/同名保护/传输后继续 shell 命令通过，交互式压测连续两次 36/36 共 72/72；尾包竞态已由尾包过滤窗与 10×CAN 取消修复；复核后进一步以入站终止扫描 + 出站尾帧闸门修复真实 App 本地 `rz` 重复 ZFIN 应答污染 tty 输入/历史及提示符丢失的问题（见 HANDOFF 复核整改）。提交和推送需另行确认。

**UI 状态**：长尾面板入口由 `MXLongTailActions` 提供（宏、多重执行、SSH 转发、串口、VNC、ZModem 面板）；ZModem 另支持终端流自动接管（本地 PTY 与 SSH 终端，串口面板默认关闭、需显式勾选启用 ZModem 自动接管；传输中状态栏显示以文件为中心的主方向进度；发送授权按窗格限期一次性生效，无有效授权时远端请求需确认，发送来源取自 ZModem 面板在当前窗格最近选定的本地文件）；菜单「宏」仍仅显示状态栏提示。

---

## 主界面（UI）：原生 AppKit 主界面

**目标**：按 `pixel-spec.md` 实现 MobaXterm 风格 macOS 原生主界面，代码位于 `Sources/MacXterm/UI/`。

**阶段结果**：13 个 Swift 文件已落地。`main.swift` 无参数启动 `NSApplication` + `MXAppDelegate` → `MXMainWindowController`，打包的 `MacXterm.app` 与 `swift run MacXterm` 共用该入口。深色基准与 `MXTheme` 深浅色 token（菜单/⌘T 切换）；原生透明标题栏预留 28px 交通灯空间、屏幕顶部 App 菜单、系统 overlay 滚动条；工具栏、标签栏（快速连接 `user@host`）、会话树、主页（最近 9 个会话与搜索）、`MXTerminalView`/`MXTerminalSplitView` 终端与分屏、`MXSFTPPanelView` 本地/远程文件浏览与传输、`MXStatusBarView` 状态栏均已实现。连接点：`SessionService` + `KeychainCredentialStore`、`TabManager`/`PtySession`、`MXSSHReconnectController`（`SSHConnection`/`SSHSession` + `ConnectionManager` 自动重连，首次主机密钥 `NSAlert` 指纹确认）、`RDPClient` + `RDPCertificateAlert`、`LocalSftpClient` / `RemoteSftpClient`。SSH 终端与 SFTP 的 RSA 私钥、ssh-agent、bcrypt 加密私钥认证经系统 `/usr/bin/ssh` 回退（`SystemSSHSession` / `SystemSSHSftpTransport`，主机密钥原生确认 + 临时 known_hosts，askpass 一次性 socket）；SFTP 支持符号链接跳过、`.macxterm-part` 断点续传（仅普通且小于待传文件的临时文件）、优先 posix-rename 的原子替换与备份-回滚回退、失败/取消清理；终端宽度由生成的 Unicode 16.0.0 表给出。本轮并行补齐功能缺口：VNC 高级编码（Tight/ZRLE/Hextile/CopyRect）与滚轮；ZModem 终端流自动接管（本地 PTY 与 SSH 终端）；纯 Swift SSH 认证（`OpenSSHBcrypt` 的 bcrypt_pbkdf + AES-256-CTR 解密、`Vendor/swift-nio-ssh` 自定义公钥签名入口支持 RSA 与 ssh-agent；仅非 aes256-ctr 的 bcrypt 带口令时仍回退系统 ssh）。

**验收状态**：UI 兼容测试 35 项通过，全套 361 项 0 失败（默认跳过 31 项回环/硬件依赖，启用后仅跳过物理串口 1 项）；`SFTPSshdIntegrationTests` 13 项（纯 Swift RSA/bcrypt/agent、legacy chacha20-poly1305 系统回退与 askpass、主机密钥拒绝、续传/清理/原子覆盖、符号链接跳过等）；`PureSwiftSSHSshdIntegrationTests` 6 项（明文 RSA、bcrypt aes128-ctr/aes256-cbc 等、ssh-agent RSA/Ed25519、慢/挂起/关闭取消 agent 的交互 shell 与 SFTP 往返）；`VNCEncodingTests` 25 项、`ZModemAutoTests` 41 项（含按窗格一次性授权、确认批准/拒绝、过期与跨窗格隔离）、`ZModemTailPolicyTests` 5 项（含出站闸门前缀向量）、`ZModemLocalTerminalTests` 4 项（真实本地 PTY+lrzsz 收发/连续接收/冲突失败，校验写回帧、可见提示符、后续命令、真实 zsh 历史）、`TermWidthTests` 18 项、`SystemSSHTests` 8 项、`PtyLifecycleTests` 4 项均通过；真实 lrzsz 与隔离 sshd 的 ZModem 交互压测 72/72。真实 GUI 已验证：打包后的真实 `MacXterm.app` 启动、主界面与终端渲染、在真实终端内 `sz` 自动接收 3 MiB（逐字节一致、文件中心状态栏进度、无悬浮横幅、完成后提示符立即可见、后续 `echo` 正常输出、退出后 `.zsh_history` 仅含真实输入三行且无尾帧）、无待发送文件时 `rz` 取消提示；并通过真实面板「选择…」在 NSOpenPanel 选中文件后关闭面板、在真实终端键入 `rz` 自动发送 1.5 MiB 到隔离目录（逐字节一致，“ZModem 发送完成：r9-upload.bin”，提示符立即可见，后续 `echo` 正常，退出后 `.zsh_history` 仅含 `rz`/`echo`/`exit` 三行且无尾帧污染）；授权消费后真实 App 系统模态 `NSAlert` 再次确认（文件名 `r9-upload.bin`、大小 1.6 MB、完整路径、目标本地终端），拒绝后无新文件并恢复 shell，允许一次后发送 1.5 MiB 逐字节一致并消费授权，第三次 `rz` 再次确认；点击状态栏“显示发送文件”成功在 Finder 打开并选中源文件。真实 NSWindow harness 验证 VNC Tight/ZRLE/Hextile 画面与滚轮、SFTP「使用 ssh-agent」复选框渲染与点击、注入待发送文件的真实 PTY 双向收发。打包与 ad-hoc 签名验证通过，`codesign --verify --deep --strict` 通过。像素叠图比对因仓库无参考截图未做，不宣称视觉对齐达标。

**三项完善（2026-12-28）**：VNC TLS-first 慢速分片/混合编码/重连回环夹具；RDP 证书例外按指纹绑定并在证书变更时重新提示；串口取消 10×CAN 写满；`MacXterm ssh-config --check` 预检、每跳结构化主机密钥确认、纯 Swift opt-in 提示；状态栏窄窗口截断与最近传输记录/一键定位重试。全套 361 项 0 失败（默认跳过 31）。

**隔离验证（2026-12-28）**：`python3 scripts/verify-ssh-config-optin.py`（手动 App 试连加 `--keep-running`）用临时目录和两个回环 sshd 生成隔离 `ssh_config.isolated`，设置 `MACXTERM_SSH_CONFIG` 后跑通全套 361 项 0 失败（默认跳过 31）；`SSHConfigOptInIntegrationTests` 覆盖环境变量 opt-in、危险指令忽略、严格密钥确认/拒绝、临时配置与 known_hosts 清理，`SSHConfigMultiHopTests` 覆盖多跳别名。

**本轮完善（2026-12-28）**：VNC Tight PNG/EXIF 5–8 实际旋转/16bpp Raw 解码；SSH agent 等待状态与取消按钮、系统回退说明；SFTP 续传前缀内容核对与备份恢复提示；ZModem 等待提示行内拼接修复（真实 App 截图 `/tmp/mx-gui-walk/r10-wait-fix.png`）。全套 361 项 0 失败（默认跳过 31）。仍未对接真实 VNC/RDP 服务器，未自研 ChaCha20-Poly1305 私钥解密（3DES-CBC 与 AES-GCM 已支持），默认不读取用户 `~/.ssh/config`；显式设置 `MACXTERM_SSH_CONFIG` 后按白名单解析并支持 ProxyJump，ZModem 串口自动接管已接入（默认关闭，需在串口面板显式勾选“启用 ZModem 自动接管”，使用全局变量一次性授权；无物理串口硬件，收发以 PTY + 真实 lrzsz 验证）。

**未覆盖**：纯 Swift bcrypt 解密支持 AES CTR/CBC、3des-cbc 与 aes128/256-gcm@openssh.com；仅 `chacha20-poly1305@openssh.com` 带口令时回退系统 ssh。默认不读用户 `~/.ssh/config`；显式设置 `MACXTERM_SSH_CONFIG` 时按白名单解析并支持 ProxyJump；VNC 高级编码仅保证 32bpp depth24 true-color，Tight PNG 已支持解码，未对接真实 VNC 服务器；持久 zlib 流形似头的延续偶然被旧流解出时无法判定服务器意图，JPEG 上限依赖 ImageIO 正确报告尺寸，Tight JPEG 按 EXIF 5–8 实际旋转像素；ZModem 串口自动接管已接入串口面板（默认关闭需显式勾选），取消瞬间已在途的 ZDATA 可能短暂显示，完成接收后孤立无换行 `OO` 与普通文本存在固有歧义（超时时仅当后续可打印文本像 shell 提示符才剥离 `OO`；纯 `OO` 静默到期仍按尾包处理，若正文 `OO` 与换行间隔超过静默窗可能丢失该两字母）；SFTP 续传已核对临时片段前缀内容（不宣称整文件校验），标准 RENAME 的备份-回滚回退非原子且断线可能遗留备份，同名既有普通 `.macxterm-part` 视为续传片段，符号链接一律跳过；ssh-agent 签名超时/取消后后台线程可能直到 socket 5 秒收发超时才释放（不阻塞事件循环与认证返回）；像素叠图比对。

---

## 完成后的收尾

1. `README.md` 更新为实际功能清单。
2. 全量 `swift test` 回归。
3. 向用户汇报：已完成项 / 需用户真实环境验证项 / 未完成项（如实）。


**发布前工程（本轮部分）**：新增 `scripts/check-release.py`、`scripts/build-universal.sh` 与 `.github/workflows/ci.yml`；本机 FreeRDP bottle 仅 arm64，Universal `.app` 未产出（脚本会明确拒绝），CI 托管运行尚未验证；x86_64 MacXterm CLI 交叉构建经 Rosetta 冒烟返回 0。进程内真实 AppKit harness（真实菜单/主窗口/本地 PTY/lrzsz）已验证面板按窗格授权、跨标签不发送、批准后发送一次并消费授权、二次请求拒绝不发送（`/tmp/mx-abd-probe/auth-harness18.out`）；解锁后已在打包真实 App 中补测系统模态确认弹窗、拒绝/允许一次/再次确认与无悬浮横幅的新进度/状态栏，证据见 HANDOFF。
