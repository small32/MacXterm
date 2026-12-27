import Foundation

public enum SplitAxis: Equatable {
    case horizontal, vertical
}

public indirect enum PaneLayout: Equatable {
    case pane(UUID)
    case split(SplitAxis, PaneLayout, PaneLayout)

    public var paneIDs: [UUID] {
        switch self {
        case let .pane(id): return [id]
        case let .split(_, first, second): return first.paneIDs + second.paneIDs
        }
    }

    fileprivate func replacing(_ id: UUID, with replacement: PaneLayout?) -> PaneLayout? {
        switch self {
        case let .pane(current): return current == id ? replacement : self
        case let .split(axis, first, second):
            guard let left = first.replacing(id, with: replacement) else { return second }
            guard let right = second.replacing(id, with: replacement) else { return first }
            return .split(axis, left, right)
        }
    }
}

public struct TerminalTab: Identifiable, Equatable {
    public let id = UUID()
    public fileprivate(set) var sessionPath: SessionPath?
    public fileprivate(set) var layout: PaneLayout
    public fileprivate(set) var activePaneID: UUID
}

/// 与 PtySession 的输出、退出回调一样，在主线程使用。
public final class TabManager {
    public private(set) var tabs: [TerminalTab] = []
    public private(set) var activeTabID: UUID?
    public var activeTab: TerminalTab? { tabs.first { $0.id == activeTabID } }
    public var onOutput: ((UUID, Data) -> Void)?
    private var sessions: [UUID: PtySession] = [:]

    public init() {}

    deinit {
        for session in sessions.values { session.terminate() }
    }

    private func startPane(command: String?) -> UUID? {
        let id = UUID()
        let session = PtySession()
        session.onOutput = { [weak self] data in
            guard let self, sessions[id] != nil else { return }
            onOutput?(id, data)
        }
        session.onExit = { [weak self] in self?.closePane(id) }
        guard session.start(command: command) else { return nil }
        sessions[id] = session
        return id
    }

    @discardableResult
    public func createTab(sessionPath: SessionPath? = nil, command: String? = nil) -> TerminalTab? {
        guard let pane = startPane(command: command) else { return nil }
        let tab = TerminalTab(sessionPath: sessionPath, layout: .pane(pane), activePaneID: pane)
        tabs.append(tab)
        activeTabID = tab.id
        return tab
    }

    public func bind(_ path: SessionPath?, to tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[index].sessionPath = path
    }

    public func selectTab(_ id: UUID) {
        if tabs.contains(where: { $0.id == id }) { activeTabID = id }
    }

    private func tabIndex(containing pane: UUID) -> Int? {
        tabs.firstIndex { $0.layout.paneIDs.contains(pane) }
    }

    public func selectPane(_ id: UUID) {
        guard let index = tabIndex(containing: id) else { return }
        tabs[index].activePaneID = id
        activeTabID = tabs[index].id
    }

    @discardableResult
    public func split(_ id: UUID, axis: SplitAxis, command: String? = nil) -> UUID? {
        guard let index = tabIndex(containing: id), let next = startPane(command: command) else { return nil }
        let branch = PaneLayout.split(axis, .pane(id), .pane(next))
        tabs[index].layout = tabs[index].layout.replacing(id, with: branch)!
        tabs[index].activePaneID = next
        activeTabID = tabs[index].id
        return next
    }

    public func closePane(_ id: UUID) {
        guard let index = tabIndex(containing: id) else { return }
        guard let layout = tabs[index].layout.replacing(id, with: nil) else {
            closeTab(tabs[index].id)
            return
        }
        tabs[index].layout = layout
        if tabs[index].activePaneID == id { tabs[index].activePaneID = layout.paneIDs[0] }
        sessions.removeValue(forKey: id)?.terminate()
    }

    public func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        if activeTabID == id { activeTabID = index < tabs.count ? tabs[index].id : tabs.last?.id }
        for pane in tab.layout.paneIDs { sessions.removeValue(forKey: pane)?.terminate() }
    }

    public func processIdentifier(for paneID: UUID) -> pid_t? {
        sessions[paneID]?.processIdentifier
    }

    public func resize(_ paneID: UUID, cols: UInt16, rows: UInt16) {
        sessions[paneID]?.resize(cols: cols, rows: rows)
    }

    /// 返回是否向运行中的 PTY 提交输入，不代表命令执行成功。
    @discardableResult
    public func write(_ text: String, to paneID: UUID) -> Bool {
        guard let session = sessions[paneID], session.isRunning else { return false }
        session.write(text)
        return true
    }

    @discardableResult
    public func write(_ text: String, to paneIDs: Set<UUID>) -> Set<UUID> {
        paneIDs.filter { write(text, to: $0) }
    }

    /// 原样写入字节（ZModem 二进制协议、转义序列或已编码文本）；返回是否提交到运行中的 PTY。
    @discardableResult
    public func write(data: Data, to paneID: UUID) -> Bool {
        guard let session = sessions[paneID], session.isRunning else { return false }
        session.write(data: data)
        return true
    }
}
