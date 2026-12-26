# MacXterm

> **协议说明：** 本项目采用 [MIT + No Capture License (MITNC-1.1)](LICENSE)（SPDX：`LicenseRef-MITNC-1.1`），详见 [LICENSE](LICENSE)。
> **License note:** This project is licensed under the [MIT + No Capture License (MITNC-1.1)](LICENSE) (SPDX: `LicenseRef-MITNC-1.1`). See [LICENSE](LICENSE).


MobaXterm 风格的**原生 macOS 终端**（Swift + AppKit），个人研究用独立实现。

> 当前阶段：功能代码优先。界面与 UI 测试在 macOS 上完成。

## 结构

```
Package.swift
Sources/MacXterm/
  main.swift              CLI 入口（about / decode / import / export / list）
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
    Desktop/              VNC 帧缓冲与远程桌面书签参数
    Forwarding/           系统 OpenSSH 转发进程
    Serial/               串口配置与双向读写
    ZModem/               lrzsz 字节流适配
    TerminalMacro.swift   显式录制与定向回放
  Resources/Assets/       像素级复刻用 sprite（已脱敏）
Tests/MacXtermTests/     功能测试（codec / INI / store / service / 终端 / SSH 配置 / 私钥解析 / SFTP 协议 / 凭据 / 连接状态机）
pixel-spec.md             从截图实测反推的像素规格
```

## 构建（在 macOS 上）

```bash
cd MacXterm
swift build
swift test
```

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
- `DesktopEndpoint(bookmark:)` 解析 VNC / RDP 书签。`VNCClient(endpoint:trustedRootDER:tlsPassword:)` 默认要求先建立 TLS 并校验服务器证书（系统根或单独指定的根，不做回退），再走 RFB 3.8 Raw 和 VNC 口令认证；口令最长 8 个 ASCII 字节，只在已认证的 TLS 连接收到认证挑战后读取。认证失败或被拒绝后不能复用客户端。`allowUnencryptedNone` 是单独的安全例外，仅供可信隧道或本地诊断。`connect()`、`nextFrame()` 在后台串行调用，给出 RGBA/CGImage 帧，支持键鼠输入。非标准 TLS 端口或 TLS 代理地址保护方式需由调用方明确选择，当前不自动嵌入代理，也不是标准 VeNCrypt。
`SessionService.secureVNC(for:credentials:trustedRootDER:)` 和 `startRDP(for:credentials:executable:)` 以精确的会话路径读取密码。VNC 已在隔离的本机 TLS/RFB 端点通过 TLS 1.2 握手（钉扎根）、口令认证、ServerInit、2×2 首帧像素和键鼠消息的逐字节复验；不受信证书、错误钉扎、主机名不符、TLS 1.1、明文 TCP 和仅 None 的服务器均被拒绝且不读取口令。未对接真实 VNC 服务器或桌面。
RDP 使用外部 FreeRDP 3 客户端进程，强制 NLA 和拒绝不信任服务器证书；密码经 stdin，不进参数或临时文件。`exitStatus == 0` 不单独表示已成功登录，也不保证有显示会话；安装独立 FreeRDP（`brew install freerdp`）并在有图形桌面的测试主机核对 NLA/证书失败和成功交互。临时解包的 FreeRDP 3.35.0 已完成本机回环连接尝试、传输失败报告与主动停止验证（收到合成的非 RDP 响应后记录传输失败并等待重试，由 `stop()` 终止）；未安装到系统，也没有真实 RDP 桌面验收。用户名按 FreeRDP 上游接口经 `/u:` 传入 argv，密码只经 stdin。`/cert:deny` 严格拒绝未登记证书，首次连接新服务器需先将其证书登记到 FreeRDP 证书库。设置 `MACXTERM_TEST_FREERDP_BIN` 指向已安装的 FreeRDP 3 客户端可运行本地失败路径测试（默认跳过）。
- `SSHForwardingSession` 启动独立的系统 SSH 进程，支持本地、远程和动态 SOCKS 转发。要求主机密钥已受信、可非交互公钥登录，监听请求限定回环地址；远端绑定仍受服务端配置控制。持有对象维持进程，`stop()` 停止。进程存活不代表转发就绪。
- `SerialPort` 默认 115200、8N1、无流控。接收回调运行在后台队列，非阻塞写入返回字节数，未写部分需重试。等待 `onClose` 后再打开同一设备。
- `ZModemTransfer` 依赖 `brew install lrzsz` 和 macOS `sandbox-exec`。在独立工作线程分别调用 `writeFromPeer`、`readForPeer` 传递原始字节；输出读尽后调用 `finish()`。接收目录需支持硬链接，不覆盖同名文件。设置 `LRZSZ_TEST_BIN="$(brew --prefix lrzsz)/bin"` 可启用真实收发测试；经隔离 `sshd` 的上传、下载与同名保护已用临时驱动实测通过（262,144 字节逐字节一致），该驱动未入库。物理串口验收另用 `MACXTERM_SERIAL_CONFIRM=TX_RX_LOOPBACK` 和 `MACXTERM_SERIAL_DEVICE=/dev/cu.<已确认回环端口>`，未确认设备时跳过；本机只发现调试控制台、蓝牙及一个未识别节点，未打开物理设备。
转发实测：在 macOS 上用临时 `sshd`、临时公钥和独立 `known_hosts`，设置 `MACXTERM_TEST_SSH_FORWARDING=1` 运行 `ForwardingIntegrationTests.testLoopbackForwarding`。测试验证本地、远程及动态 SOCKS 回环字节和停止回收，不改用户 SSH 配置。

## 说明

- 会话数据格式来自 `pixel-spec.md` 与静态逆向；未知字段原样保留，不猜语义。
- 导出保真：有原始串时按原布局重建，只覆盖 host/port/user；无原始串时用实测模板。
- 会话串样例均已脱敏（不含真实 IP、用户名、密钥）。
- 凭据：密码/私钥口令只存 macOS 钥匙串（`KeychainCredentialStore`），TSV/INI 仅含主机、端口、用户、分组、lastUsed 等非敏感字段；`credential` 命令的秘密只从 stdin 读取、不打印。
- SSH 连接层基于 SwiftNIO SSH：已支持密码/未加密 OpenSSH 私钥（Ed25519、ECDSA P-256/384/521）认证与远程 shell 会话；该实现不支持加密私钥、RSA 私钥或 ssh-agent。端口转发另用系统 OpenSSH。
- 终端：`TermScreen` 支持 256 色/真彩色、scrollback、备用屏、滚动区域与鼠标模式（1000/1002/1003/1006/1015）编码；`PtySession` resize 发 SIGWINCH、提供系统剪贴板读写；已用真实 shell 验证 ls/vim/top。
- SFTP：`RemoteSftpClient` 通过 SSH 打开 `sftp` 子系统，已实现 listDirectory/download/upload/createDirectory/remove/rename（SFTP v3，32KB 分块 + 进度回调）；`LocalSftpClient` 用于本地侧浏览。
