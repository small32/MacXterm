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

## 说明

- 会话数据格式来自 `pixel-spec.md` 与静态逆向；未知字段原样保留，不猜语义。
- 导出保真：有原始串时按原布局重建，只覆盖 host/port/user；无原始串时用实测模板。
- 会话串样例均已脱敏（不含真实 IP、用户名、密钥）。
- 凭据：密码/私钥口令只存 macOS 钥匙串（`KeychainCredentialStore`），TSV/INI 仅含主机、端口、用户、分组、lastUsed 等非敏感字段；`credential` 命令的秘密只从 stdin 读取、不打印。
- SSH 连接层基于 SwiftNIO SSH：已支持密码/未加密 OpenSSH 私钥（Ed25519、ECDSA P-256/384/521）认证与远程 shell 会话；加密私钥、RSA 私钥、ssh-agent、端口转发尚未支持。
- 终端：`TermScreen` 支持 256 色/真彩色、scrollback、备用屏、滚动区域与鼠标模式（1000/1002/1003/1006/1015）编码；`PtySession` resize 发 SIGWINCH、提供系统剪贴板读写；已用真实 shell 验证 ls/vim/top。
- SFTP：`RemoteSftpClient` 通过 SSH 打开 `sftp` 子系统，已实现 listDirectory/download/upload/createDirectory/remove/rename（SFTP v3，32KB 分块 + 进度回调）；`LocalSftpClient` 用于本地侧浏览。
