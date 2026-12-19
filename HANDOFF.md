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
    Session.swift           会话模型：SessionPath（层级路径主键）、Session、ConnectionParams、SessionKind
    BookmarkCodec.swift     格式 A/B/C 编解码 + BookmarkTemplate（实测骨架模板）
    IniDocument.swift       字节保真 INI：逐字节切行、GBK 保真、BOM/CRLF 保留、按节替换
    SessionStore.swift      TSV 存储：逐行容错、options 转义、BOM 头
    SessionService.swift    业务服务：INI 导入、导出（模板保真）、会话树
    PtySession.swift        macOS 原生 PTY：openpty + fork/exec + waitpid，GCD 读源
    TermScreen.swift        VT/ANSI 终端屏幕模型：光标/清屏/SGR 16色，plainText
    SftpClient.swift        SFTP 协议抽象 + LocalSftpClient（本地浏览，可用）
  Resources/Assets/         sprite 资源（11 张 png，已脱敏），供界面复刻用
Tests/MacXtermTests/        5 个测试文件：codec / INI / store / service / 终端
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

1. **编译未验证（最高优先）**：本机（Windows）无 Swift 工具链，所有代码从未编译过。接手者需在 macOS 上执行 `swift build && swift test`，把编译错误修掉。已知风险点：
   - `PtySession.swift` 中 `_ = POSIXError(...)` 的构造写法可能不对
   - `openpty`/`TIOCSCTTY` 的 import 可用性（Darwin 模块）
   - `TermScreen.swift` 中 `trimmingTrailingWhitespace` 扩展写法
2. **SFTP 远程传输层未接入**：`RemoteSftpClient` 所有方法抛"待传输层接入"。需要接 SSH 库（SwiftNIO SSH 或 libssh2），认证支持密码/私钥/agent。
3. **PTY 未在真实环境验证**：fork/exec、窗口大小、退出回收都需在 macOS 上跑通。
4. **SSH 连接层完全未实现**（功能核心，见优先级）。
5. **界面未开始**（用户安排，Agent 不做）。

## 6. 功能补齐优先级（与用户确认过）

| 优先级 | 功能 | 状态 |
|---|---|---|
| P0 | macOS 编译验证 + 修错 | 待接手者执行 `swift build/test` |
| P1 | SSH 连接层（SwiftNIO SSH 或 libssh2 选型待定） | 未开始 |
| P2 | SFTP 远程传输（接 P1 的 SSH 子系统） | 抽象已就位 |
| P3 | 终端交互完善（真彩色、鼠标、剪贴板、resize 同步） | 依赖 P0 |
| P4 | 会话管理（连接状态、重连、钥匙串凭据、分组排序） | 依赖 P1 |
| P5 | 多标签/分屏（多 PTY 实例） | 依赖 P3 |
| P6 | RDP / VNC（协议栈大，放到 SSH/SFTP 稳定后） | 未开始 |
| P7 | 多重执行、SSH 隧道、串口、ZModem、宏 | 长尾 |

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
