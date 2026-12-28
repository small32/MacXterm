import Foundation
import NIOCore

/// 将 ssh-agent 签名移出 NIO event loop。
///
/// 每次请求在专用后台串行队列执行阻塞的 `SSHAgentClient.sign`，结果经 EventLoopPromise 回到其所属事件循环；
/// 同一 promise 至多完成一次（成功、失败、超时或连接关闭取消）。event loop 不等待后台结果，签名期间仍可
/// 调度定时器、读写其他连接数据。串行队列避免多个并发认证同时压向 agent，并让单个卡死的请求不并发扩散。
/// 给 UI 展示的 agent 签名状态；不含密钥路径、算法细节之外的秘密。
public enum SSHAgentSignState: Equatable, Sendable {
    case waiting(keyCount: Int, algorithm: String)
    case succeeded
    case failed(reason: String)
    case cancelled

    public var displayText: String {
        switch self {
        case .waiting(let keyCount, let algorithm):
            return "等待 ssh-agent 签名（\(keyCount) 个候选密钥，\(algorithm)）… 可在连接状态栏取消"
        case .succeeded:
            return "ssh-agent 签名完成"
        case .failed(let reason):
            return "ssh-agent 签名失败：\(reason)"
        case .cancelled:
            return "已取消等待 ssh-agent 签名"
        }
    }
}

final class SSHAgentSigner: @unchecked Sendable {
    /// 状态回调在主线程发布；连接失效/取消时立即通知 UI 收起等待态。
    var onStateChange: ((SSHAgentSignState) -> Void)?

    /// 单次签名从提交到完成的等待上限（含在串行队列排队的时间）。
    /// 比 agent socket 单次收发超时长、比默认 SSH 握手超时短：慢 agent 仍可成功，卡死的 agent 不会无限等待。
    static let defaultTimeout: TimeInterval = 12

    private struct Pending {
        let promise: EventLoopPromise<Data>
        let timeoutTask: Scheduled<Void>
    }

    private let client: SSHAgentClient
    private let queue: DispatchQueue
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var pending: [UUID: Pending] = [:]
    private var isClosed = false

    init(
        client: SSHAgentClient,
        timeout: TimeInterval = SSHAgentSigner.defaultTimeout,
        queue: DispatchQueue = DispatchQueue(label: "MacXterm.SSHAgent.sign", qos: .userInitiated)
    ) {
        self.client = client
        self.timeout = timeout.isFinite && timeout > 0 ? timeout : SSHAgentSigner.defaultTimeout
        self.queue = queue
    }

    /// 请求签名，返回绑定到 `eventLoop` 的结果 future；调用方可立即返回，由事件循环异步接收结果。
    func sign(blob: Data, data: Data, algorithm: String, on eventLoop: EventLoop) -> EventLoopFuture<Data> {
        let promise = eventLoop.makePromise(of: Data.self)
        sign(blob: blob, data: data, algorithm: algorithm, promise: promise)
        return promise.futureResult
    }

    /// 使用调用方提供的 promise 请求签名；无论成功、失败、超时或取消，都恰好完成它一次。
    func sign(blob: Data, data: Data, algorithm: String, promise: EventLoopPromise<Data>) {
        let id = UUID()
        let timeoutNanoseconds = Int64((timeout * 1_000_000_000).rounded())
        lock.lock()
        if isClosed {
            lock.unlock()
            promise.fail(SSHError.authenticationFailed("SSH 连接已关闭，已取消等待 ssh-agent 签名"))
            return
        }
        let waitingCount = pending.count + 1
        let timeoutTask = promise.futureResult.eventLoop.scheduleTask(in: .nanoseconds(timeoutNanoseconds)) { [weak self] in
            guard let self else { return }
            self.finish(id, with: .failure(SSHError.timeout))
        }
        pending[id] = Pending(promise: promise, timeoutTask: timeoutTask)
        let client = self.client
        let queue = self.queue
        lock.unlock()
        emit(.waiting(keyCount: waitingCount, algorithm: algorithm))

        queue.async {
            let outcome: Result<Data, Error>
            do {
                outcome = .success(try client.sign(blob: blob, data: data, algorithm: algorithm))
            } catch {
                outcome = .failure(error)
            }
            self.finish(id, with: outcome)
        }
    }

    /// 关闭签名器并立即失败所有未完成请求；已投递到后台的阻塞调用即使之后返回也不会再次完成 promise。
    func cancelPending() {
        let reason = SSHError.authenticationFailed("SSH 连接已关闭，已取消等待 ssh-agent 签名")
        lock.lock()
        isClosed = true
        let entries = Array(pending.values)
        pending.removeAll()
        lock.unlock()
        for entry in entries {
            entry.timeoutTask.cancel()
            entry.promise.fail(reason)
        }
        if !entries.isEmpty { emit(.cancelled) }
    }

    private func emit(_ state: SSHAgentSignState) {
        guard let onStateChange else { return }
        if Thread.isMainThread { onStateChange(state) }
        else { DispatchQueue.main.async { onStateChange(state) } }
    }

    /// 原子地取走待完成条目：只有第一个到达的完成者（结果、超时或取消）有权完成 promise。
    private func finish(_ id: UUID, with outcome: Result<Data, Error>) {
        lock.lock()
        guard let entry = pending.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        lock.unlock()
        entry.timeoutTask.cancel()
        switch outcome {
        case .success(let signature):
            emit(.succeeded)
            entry.promise.succeed(signature)
        case .failure(let error):
            emit(.failed(reason: error.localizedDescription))
            entry.promise.fail(error)
        }
    }
}
