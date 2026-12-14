import CoreDomain
import Darwin
import Foundation
import SessionFeature

/// One atomic index per logical session binds intent, active transaction and all revisions.
public actor RuntimeSwitchTransactionStore: RuntimeSwitchTransactionStoring {
    public static let shared = RuntimeSwitchTransactionStore(files: .standard)
    let files: RuntimeSwitchPrivateFiles
    public private(set) var failures: [SessionID: String] = [:]

    private struct Index: Codable {
        var version = 1
        var active: UUID?
        var transactions: [String: RuntimeSwitchTransaction] = [:]
    }

    init(files: RuntimeSwitchPrivateFiles) {
        self.files = files
    }

    public func acquire(sessionID: SessionID) throws -> any RuntimeSwitchLease {
        let directory = try files.directory(for: sessionID.rawValue)
        let fd = try files.openPrivate(directory.appending(path: "switch.lease"), flags: O_RDWR | O_CREAT)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw RuntimeSwitchTransactionError.busy
        }
        return FileLease(fd)
    }

    public func begin(_ intent: RuntimeSwitchIntent) throws -> RuntimeSwitchTransaction {
        try files.locked(session: intent.source.id.rawValue) { directory in
            var index = try read(directory, sessionID: intent.source.id)
            let key = intent.requestID.uuidString.lowercased()
            if let original = index.transactions[key] {
                guard original.intent.matches(intent) else { throw RuntimeSwitchTransactionError.conflict }
                return original
            }
            if let active = index.active,
               let record = index.transactions[active.uuidString.lowercased()], !record.phase.isTerminal {
                throw RuntimeSwitchTransactionError.busy
            }
            let record = RuntimeSwitchTransaction(intent: intent)
            index.active = intent.requestID
            index.transactions[key] = record
            try write(index, directory: directory)
            return record
        }
    }

    public func save(_ transaction: RuntimeSwitchTransaction, expectedRevision: UInt64) throws {
        try files.locked(session: transaction.intent.source.id.rawValue) { directory in
            var index = try read(directory, sessionID: transaction.intent.source.id)
            let key = transaction.intent.requestID.uuidString.lowercased()
            guard index.active == transaction.intent.requestID,
                  let original = index.transactions[key], original.intent == transaction.intent,
                  original.revision == expectedRevision, transaction.revision == expectedRevision + 1,
                  !original.phase.isTerminal else { throw RuntimeSwitchTransactionError.conflict }
            index.transactions[key] = transaction
            try write(index, directory: directory)
        }
    }

    public func pending() throws -> [RuntimeSwitchTransaction] {
        let root = try files.validatedRoot()
        let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var result: [RuntimeSwitchTransaction] = []
        for directory in directories {
            guard let uuid = UUID(uuidString: directory.lastPathComponent) else { continue }
            let sessionID = SessionID(rawValue: uuid)
            do {
                let index = try files.locked(session: uuid) { try read($0, sessionID: sessionID) }
                if let active = index.active, let record = index.transactions[active.uuidString.lowercased()],
                   !record.phase.isTerminal {
                    result.append(record)
                }
                failures[sessionID] = nil
            } catch { failures[sessionID] = error.localizedDescription }
        }
        return result
    }

    /// A tile's most recent transaction: only that one says what its binding was left at.
    public func latest(sessionID: SessionID) throws -> RuntimeSwitchTransaction? {
        let index = try files.locked(session: sessionID.rawValue) { try read($0, sessionID: sessionID) }
        return index.active.flatMap { index.transactions[$0.uuidString.lowercased()] }
    }

    /// A returning native goal may resume only with the earlier committed source identity.
    public func committedSourceGoal(
        sessionID: SessionID, provider: RuntimeProviderID, threadID: String,
    ) throws -> RuntimeHandoffGoal? {
        try files.locked(session: sessionID.rawValue) { directory in
            let index = try read(directory, sessionID: sessionID)
            return index.transactions.values.filter {
                $0.phase == .committed && $0.intent.sourceTarget.provider == provider
                    && $0.intent.source.threadID == threadID
            }.max(by: { $0.intent.source.updatedAt < $1.intent.source.updatedAt })?.goal
        }
    }

    private func read(_ directory: URL, sessionID: SessionID) throws -> Index {
        let path = directory.appending(path: "switch.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return Index() }
        let fd = try files.openPrivate(path, flags: O_RDONLY)
        defer { close(fd) }
        guard let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd(),
              let index = try? JSONDecoder().decode(Index.self, from: bytes), index.version == 1,
              index.transactions.allSatisfy({ key, value in
                  key == value.intent.requestID.uuidString.lowercased() && value.intent.source.id == sessionID
              }), index.active.map({ index.transactions[$0.uuidString.lowercased()] != nil }) ?? true
        else { throw RuntimeSwitchTransactionError.invalidState }
        return index
    }

    private func write(_ index: Index, directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try files.write(encoder.encode(index), to: directory.appending(path: "switch.json"))
    }
}

private final class FileLease: RuntimeSwitchLease, @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?

    init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit { release() }

    func release() {
        lock.withLock {
            guard let descriptor else { return }
            flock(descriptor, LOCK_UN)
            close(descriptor)
            self.descriptor = nil
        }
    }
}
