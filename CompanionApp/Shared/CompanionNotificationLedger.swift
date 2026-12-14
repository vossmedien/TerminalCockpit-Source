import CompanionAPI
import Darwin
import Foundation
import Synchronization
import UserNotifications

/// App and NSE share opaque identities, never question text. No lock survives an await.
final class CompanionNotificationLedger: @unchecked Sendable {
    enum Failure: Error { case unavailable, corrupt }
    struct Claim: Equatable, Sendable {
        let item: String
        let occurrence: String
        let owner: UUID
    }

    struct ReadBinding: Equatable, Sendable {
        let occurrence: String
        let observed: UInt64
    }

    struct ReadTicket: Sendable {
        let generation: UInt64
        let bindings: [String: ReadBinding]
    }

    private struct Entry: Codable {
        let occurrence: String
        var observed: UInt64 = 0
        var available = true
        var announced = false
        var owner: UUID?
        var until: Date?
    }

    private struct State: Codable {
        var generation: UInt64 = 0
        var applied: UInt64 = 0
        var entries: [String: Entry] = [:]
        var resolved: [String] = []
        var previousAnnouncements: [String] = []
    }

    static let shared: CompanionNotificationLedger? = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: CompanionNotificationPrivacy.groupID)
        .map { CompanionNotificationLedger(directory: $0.appendingPathComponent("notification-state-v3")) }

    private let directory: URL
    private let processLock = Mutex(())
    private let previousAnnouncements: [String]

    init(directory: URL, previousAnnouncements: [String] = CompanionNotificationPrivacy.previousAnnouncements) {
        self.directory = directory
        self.previousAnnouncements = previousAnnouncements
    }

    func beginRead() throws -> UInt64 {
        try beginReadTicket().generation
    }

    func beginReadTicket() throws -> ReadTicket {
        try update { state in
            guard state.generation < UInt64.max else { throw Failure.corrupt }
            state.generation += 1
            return ReadTicket(generation: state.generation, bindings: state.entries.mapValues {
                ReadBinding(occurrence: $0.occurrence, observed: $0.observed)
            })
        }
    }

    /// Absence invalidates admission, but only a confirmed deletion resolves an occurrence.
    @discardableResult
    func applySnapshot(
        _ current: [String: String], generation: UInt64, closedRecordNames: Set<String> = [], read: ReadTicket? = nil,
        coveredRecordNames: Set<String>? = nil,
    ) throws -> Bool {
        try update { state in
            guard generation > 0, generation <= state.generation else { throw Failure.corrupt }
            let covered = coveredRecordNames.map(Self.closedItems)
            let unchanged = covered?.allSatisfy {
                read?
                    .matches($0, occurrence: state.entries[$0]?.occurrence, observed: state.entries[$0]?.observed) !=
                    false
            } ?? true
            if !closedRecordNames.isEmpty {
                guard let read, read.generation == generation else { throw Failure.unavailable }
                Self.resolve(Self.closedItems(closedRecordNames), read: read, in: &state)
            }
            guard generation > state.applied, unchanged else { return false }
            for item in state.entries.keys where covered?.contains(item) != false
                && current[item] != state.entries[item]?.occurrence {
                state.entries[item]?.available = false
                state.entries[item]?.owner = nil
                state.entries[item]?.until = nil
            }
            for (item, occurrence) in current where !state.resolved.contains(occurrence) {
                if state.entries[item]?.occurrence != occurrence {
                    if let old = state.entries[item], old.announced {
                        state.previousAnnouncements.append(old.occurrence)
                    }
                    state.entries[item] = Entry(
                        occurrence: occurrence, announced: state.previousAnnouncements.contains(occurrence),
                    )
                }
                state.entries[item]?.available = true
                state.entries[item]?.observed = generation
            }
            state.previousAnnouncements = Array(Set(state.previousAnnouncements)).sorted()
            guard state.entries.count <= 2048, state.resolved.count <= 8192,
                  state.previousAnnouncements.count <= 8192 else { throw Failure.unavailable }
            state.applied = generation
            return true
        }
    }

    /// A delayed deletion is bound to its original read, never to the current replacement.
    func confirmDeleted(recordNames: Set<String>, read: ReadTicket) throws {
        try update { state in
            guard read.generation > 0, read.generation <= state.generation else { throw Failure.corrupt }
            Self.resolve(Self.closedItems(recordNames), read: read, in: &state)
            guard state.resolved.count <= 8192 else { throw Failure.unavailable }
            state.applied = max(state.applied, read.generation)
        }
    }

    private static func resolve(_ items: Set<String>, read: ReadTicket, in state: inout State) {
        for item in items {
            guard let expected = read.bindings[item] else { continue }
            if let current = state.entries[item], current.occurrence == expected.occurrence,
               current.observed != expected.observed {
                continue
            }
            state.resolved.append(expected.occurrence)
            if state.entries[item]?.occurrence == expected.occurrence {
                state.entries[item] = nil
            }
        }
        state.resolved = Array(Set(state.resolved)).sorted()
    }

    func claim(item: String, occurrence: String, now: Date = Date()) throws -> Claim? {
        try update { state in
            guard var entry = state.entries[item], entry.occurrence == occurrence, entry.available, !entry.announced,
                  entry.until.map({ $0 <= now }) ?? true else { return nil }
            let claim = Claim(item: item, occurrence: occurrence, owner: UUID())
            entry.owner = claim.owner
            entry.until = now.addingTimeInterval(30)
            state.entries[item] = entry
            return claim
        }
    }

    func isHandled(item: String, occurrence: String) throws -> Bool {
        try update { state in
            state.resolved.contains(occurrence)
                || state.entries[item].map { $0.occurrence == occurrence && $0.announced } == true
        }
    }

    func currentOccurrences() throws -> Set<String> {
        try update { state in Set(state.entries.values.filter(\.available).map(\.occurrence)) }
    }

    func isCurrent(_ claim: Claim) throws -> Bool {
        try update { state in Self.matches(claim, in: state) }
    }

    /// Resolution/replacement during an async add wins over its late completion.
    @discardableResult
    func complete(_ claim: Claim, deliver: () -> Bool = { true }) throws -> Bool {
        try update { state in
            guard Self.matches(claim, in: state), deliver() else { return false }
            state.entries[claim.item]?.announced = true
            state.entries[claim.item]?.owner = nil
            state.entries[claim.item]?.until = nil
            return true
        }
    }

    func release(_ claim: Claim) throws {
        try update { state in
            guard Self.matches(claim, in: state) else { return }
            state.entries[claim.item]?.owner = nil
            state.entries[claim.item]?.until = nil
        }
    }

    func adoptShown(item: String, occurrence: String) throws {
        try update { state in
            guard state.entries[item]?.occurrence == occurrence, state.entries[item]?.available == true else { return }
            state.entries[item]?.announced = true
        }
    }

    private static func matches(_ claim: Claim, in state: State) -> Bool {
        state.entries[claim.item].map { $0.available && $0.occurrence == claim.occurrence && $0.owner == claim.owner
            && ($0.until.map { $0 > Date() } ?? false)
        } == true
    }

    private func update<Value>(_ action: (inout State) throws -> Value) throws -> Value {
        try processLock.withLock { _ in
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
            )
            let lock = directory.appendingPathComponent("notification-ledger-v3.lock")
            let descriptor = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw Failure.unavailable }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
            defer { flock(descriptor, LOCK_UN) }
            let file = directory.appendingPathComponent("notification-ledger-v3.json")
            var state = try read(file)
            let value = try action(&state)
            let bytes = try JSONEncoder().encode(state)
            guard bytes.count <= 1_048_576 else { throw Failure.unavailable }
            try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return value
        }
    }

    private func read(_ file: URL) throws -> State {
        guard FileManager.default.fileExists(atPath: file.path) else {
            return State(previousAnnouncements: previousAnnouncements)
        }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        guard bytes.count <= 1_048_576, let state = try? JSONDecoder().decode(State.self, from: bytes) else {
            throw Failure.corrupt
        }
        return state
    }
}

extension CompanionNotificationLedger {
    static func closedItems(_ names: Set<String>) -> Set<String> {
        Set(names.compactMap { name in
            if name.hasPrefix("question.") {
                return String(name.dropFirst("question.".count))
            }
            return name.hasPrefix("milestone.") ? name : nil
        })
    }
}
