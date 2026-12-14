import CoreDomain
import Foundation

/// A bounded handoff keeps slow Goal confirmation separate from terminal restoration.
actor RestartContinuationQueue {
    private let capacity: Int
    private var sessions: [WorkspaceSession] = []
    private var waitingConsumers: [CheckedContinuation<WorkspaceSession?, Never>] = []
    private var waitingProducers: [(WorkspaceSession, CheckedContinuation<Void, Never>)] = []
    private var isFinished = false

    init(capacity: Int) {
        self.capacity = capacity
    }

    func enqueue(_ session: WorkspaceSession) async {
        guard !isFinished else { return }
        if let consumer = waitingConsumers.popLast() {
            consumer.resume(returning: session)
            return
        }
        guard sessions.count >= capacity else {
            sessions.append(session)
            return
        }
        await withCheckedContinuation { waitingProducers.append((session, $0)) }
    }

    func next() async -> WorkspaceSession? {
        if !sessions.isEmpty {
            let session = sessions.removeFirst()
            admitWaitingProducer()
            return session
        }
        guard !isFinished else { return nil }
        return await withCheckedContinuation { waitingConsumers.append($0) }
    }

    func finish() {
        isFinished = true
        let consumers = waitingConsumers
        waitingConsumers.removeAll()
        consumers.forEach { $0.resume(returning: nil) }
    }

    private func admitWaitingProducer() {
        guard !waitingProducers.isEmpty, sessions.count < capacity else { return }
        let (session, producer) = waitingProducers.removeFirst()
        sessions.append(session)
        producer.resume()
    }
}
