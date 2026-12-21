# MacXterm

> **协议说明：** 本项目协议包含附加限制条款，禁止 Anthropic（Claude）及其关联公司、子公司使用本项目代码，详见 [NO-CLAUDE.md](NO-CLAUDE.md)。
> **License note:** The license of this project includes an additional restriction prohibiting use by Anthropic (Claude), its affiliates and subsidiaries. See [NO-CLAUDE.md](NO-CLAUDE.md).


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
    SessionService.swift  导入/导出/会话树
    PtySession.swift      macOS 原生 PTY（openpty + fork/exec）
    TermScreen.swift      VT/ANSI 终端屏幕模型
    SftpClient.swift      SFTP 协议抽象 + 本地文件浏览实现
  Resources/Assets/       像素级复刻用 sprite（已脱敏）
Tests/MacXtermTests/     功能测试（codec / INI / store / service / 终端）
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
```

## 说明

- 会话数据格式来自 `pixel-spec.md` 与静态逆向；未知字段原样保留，不猜语义。
- 导出保真：有原始串时按原布局重建，只覆盖 host/port/user；无原始串时用实测模板。
- 会话串样例均已脱敏（不含真实 IP、用户名、密钥）。
- `RemoteSftpClient` 的传输层尚未接入（标注为待实现），`LocalSftpClient` 可用于本地侧浏览。
