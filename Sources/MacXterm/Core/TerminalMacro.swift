import Foundation

public struct TerminalMacro: Codable, Equatable, Sendable {
    public struct Step: Codable, Equatable, Sendable {
        public let delay: Duration
        public let text: String
    }

    public enum PlaybackError: Error, Equatable {
        case targetClosed
        case invalidDelay
    }

    public let steps: [Step]

    @MainActor
    public func play(in manager: TabManager, paneID: UUID) async throws {
        try await play { manager.write($0, to: paneID) }
    }

    @MainActor
    public func play(send: (String) -> Bool) async throws {
        for step in steps {
            guard step.delay >= .zero else { throw PlaybackError.invalidDelay }
            if step.delay > .zero { try await Task.sleep(for: step.delay) }
            try Task.checkCancellation()
            guard send(step.text) else { throw PlaybackError.targetClosed }
        }
    }
}

/// 仅录制调用方显式提交的非敏感输入，不监听键盘或终端输出。
public struct MacroRecorder {
    private var steps: [TerminalMacro.Step] = []
    private var previous: ContinuousClock.Instant?
    public private(set) var isRecording = false

    public init() {}

    public mutating func start() {
        steps.removeAll()
        previous = nil
        isRecording = true
    }

    public mutating func record(_ text: String, sensitive: Bool, at time: ContinuousClock.Instant = .now) {
        guard isRecording, !sensitive, !text.isEmpty else { return }
        let elapsed = previous?.duration(to: time) ?? .zero
        steps.append(.init(delay: max(.zero, elapsed), text: text))
        previous = time
    }

    public mutating func stop() -> TerminalMacro {
        isRecording = false
        defer { steps.removeAll(); previous = nil }
        return TerminalMacro(steps: steps)
    }
}
