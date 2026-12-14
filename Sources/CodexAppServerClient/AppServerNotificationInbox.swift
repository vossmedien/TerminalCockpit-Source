import CodexAppServerProtocol
import Foundation

actor AppServerNotificationInbox {
    private struct QueuedEvent {
        let generation: UInt64
        let notification: AppServerNotification
        let byteCount: Int
    }

    private struct Waiter {
        let method: String?
        let text: String?
        let continuation: CheckedContinuation<AppServerNotification?, Never>
        let timeout: Task<Void, Never>
    }

    private let capacity = 512
    private let byteCapacity = 32 * 1024 * 1024
    private var notifications: [QueuedEvent] = []
    private var events: [QueuedEvent] = []
    private var waiters: [UUID: Waiter] = [:]
    private var generation: UInt64 = 0
    private var overflowGeneration: UInt64?
    private var droppedCount = 0
    private var questionRequests = AppServerQuestionRequests()

    func append(_ notification: AppServerNotification, byteCount: Int = 0) {
        questionRequests.observe(notification)
        generation &+= 1
        let entry = QueuedEvent(generation: generation, notification: notification, byteCount: max(0, byteCount))
        notifications.append(entry)
        _ = trim(&notifications)
        if !waiters.values.contains(where: { $0.method == nil }) {
            events.append(entry)
            let dropped = trim(&events)
            if dropped > 0 {
                droppedCount += dropped
                overflowGeneration = generation
            }
        }
        let ids = waiters.compactMap { id, waiter in
            matches(notification, method: waiter.method, text: waiter.text) ? id : nil
        }
        ids.forEach { resolve(id: $0, result: notification) }
    }

    private func trim(_ queue: inout [QueuedEvent]) -> Int {
        var bytes = queue.reduce(0) { $0 + $1.byteCount }
        var removed = 0
        while removed < queue.count, queue.count - removed > capacity || bytes > byteCapacity {
            bytes -= queue[removed].byteCount
            removed += 1
        }
        queue.removeFirst(removed)
        return removed
    }

    func wait(method: String, containing text: String, timeout: Duration) async -> Bool {
        await next(method: method, containing: text, timeout: timeout) != nil
    }

    func next(
        method: String,
        containing text: String,
        timeout: Duration,
    ) async -> AppServerNotification? {
        if notifications.contains(where: { matches($0.notification, method: method, text: text) }) {
            return notifications.last(where: { matches($0.notification, method: method, text: text) })?.notification
        }
        return await suspend(method: method, text: text, timeout: timeout)
    }

    func nextNew(method: String, timeout: Duration) async -> AppServerNotification? {
        await suspend(method: method, text: nil, timeout: timeout)
    }

    func next(
        after generation: UInt64,
        method: String,
        containing text: String,
        timeout: Duration,
    ) async -> AppServerNotification? {
        if let event = notifications.last(where: {
            $0.generation > generation && matches($0.notification, method: method, text: text)
        }) {
            return event.notification
        }
        return await suspend(method: method, text: text, timeout: timeout)
    }

    func nextNew(timeout: Duration) async -> AppServerNotification? {
        if !events.isEmpty {
            return events.removeFirst().notification
        }
        return await suspend(method: nil, text: nil, timeout: timeout)
    }

    func state() -> AppServerNotificationInboxState {
        AppServerNotificationInboxState(
            generation: generation,
            overflowGeneration: overflowGeneration,
            droppedCount: droppedCount,
        )
    }

    func pendingQuestion(
        threadID: String, turnID: String, kind: AppServerPendingQuestion.Kind,
    ) -> AppServerPendingQuestion? {
        questionRequests.waiting(threadID: threadID, turnID: turnID, kind: kind)
    }

    func resolvedQuestionOccurrenceIDs(threadID: String) -> [String] {
        questionRequests.resolvedIDs(threadID: threadID)
    }

    func acknowledgeResync(through acknowledgedGeneration: UInt64) {
        events.removeAll { $0.generation <= acknowledgedGeneration }
        if let overflowGeneration, overflowGeneration <= acknowledgedGeneration {
            self.overflowGeneration = nil
        }
    }

    private func suspend(
        method: String?,
        text: String?,
        timeout: Duration,
    ) async -> AppServerNotification? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    await self?.resolve(id: id, result: nil)
                }
                waiters[id] = Waiter(
                    method: method,
                    text: text,
                    continuation: continuation,
                    timeout: timeoutTask,
                )
            }
        } onCancel: {
            Task { await self.resolve(id: id, result: nil) }
        }
    }

    func resolveAll(with _: Bool) {
        Array(waiters.keys).forEach { resolve(id: $0, result: nil) }
    }

    private func resolve(id: UUID, result: AppServerNotification?) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: result)
    }

    private func matches(_ notification: AppServerNotification, method: String?, text: String?) -> Bool {
        if let method, notification.method != method {
            return false
        }
        guard let text else { return true }
        return notification.params?.contains(string: text) ?? false
    }
}

public struct AppServerNotificationInboxState: Equatable, Sendable {
    public let generation: UInt64
    public let overflowGeneration: UInt64?
    public let droppedCount: Int

    public var requiresResync: Bool {
        overflowGeneration != nil
    }

    public init(generation: UInt64, overflowGeneration: UInt64?, droppedCount: Int) {
        self.generation = generation
        self.overflowGeneration = overflowGeneration
        self.droppedCount = droppedCount
    }
}
