import Foundation

struct ZModemPaneSnapshot: Equatable, Sendable {
    var isOpen: Bool
    var isLocalProcess: Bool
    var processIdentifier: pid_t?
}

enum ZModemTransportWatchdogEvent: Equatable, Sendable {
    case paneClosed
    case localProcessExited
}

/// 纯状态观察器：为活动传输记录本地 PTY 的 pid，并在 tab 被移除或 PTY 退出时产生一次取消事件。
struct ZModemTransportWatchdog: Equatable, Sendable {
    private var knownPIDs: [UUID: pid_t] = [:]

    var knownPanes: [UUID] { Array(knownPIDs.keys) }

    mutating func observe(pane: UUID, snapshot: ZModemPaneSnapshot?) -> ZModemTransportWatchdogEvent? {
        guard let snapshot, snapshot.isOpen else {
            knownPIDs.removeValue(forKey: pane)
            return .paneClosed
        }
        guard snapshot.isLocalProcess else {
            knownPIDs.removeValue(forKey: pane)
            return nil
        }
        if let pid = snapshot.processIdentifier {
            knownPIDs[pane] = pid
            return nil
        }
        knownPIDs.removeValue(forKey: pane)
        return .localProcessExited
    }

    mutating func forget(_ pane: UUID) {
        knownPIDs.removeValue(forKey: pane)
    }

    mutating func reset() {
        knownPIDs.removeAll()
    }
}
