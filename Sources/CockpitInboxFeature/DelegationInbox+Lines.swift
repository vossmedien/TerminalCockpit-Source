import CoreDomain
import Darwin
import Foundation
import os
import PersistenceAPI
import ProjectFeature

public enum DelegationLineError: LocalizedError, Equatable, Sendable {
    case invalid, busy
    /// The ledger could not be read; it was moved aside under this name instead of being overwritten.
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .invalid:
            String(
                localized: "Die Auftragslinie ist ungültig: continues nennt keine passende frühere Delegation.",
                bundle: .main,
            )
        case .busy:
            String(localized: "Die Auftragslinien sind gerade gesperrt; bitte erneut versuchen.", bundle: .main)
        case let .unreadable(backup):
            String(localized: """
            Die Auftragslinien waren unlesbar und wurden als \(backup) gesichert; ihre Zähler beginnen neu.
            """, bundle: .main)
        }
    }
}

/// One small JSON file next to the receipts, written under its own lock; it survives app restarts.
/// Ceiling: the whole ledger is rewritten per change and lines idle for 30 days are dropped; a
/// file per line would replace it if the ledger grows.
public extension DelegationInbox {
    static let lineRetention: TimeInterval = 30 * 24 * 60 * 60

    /// Outside the receipts' `delegation-*.json` name space, which every receipt reader lists.
    var lineLedgerURL: URL {
        directory.appending(path: "lines-ledger.json")
    }

    /// The first release candidates named the ledger `delegation-lines.json`; it moves once.
    /// Legacy path: remove after the first installed release with this code.
    var legacyLineLedgerURL: URL {
        directory.appending(path: "delegation-lines.json")
    }

    /// Nil also when the ledger is unreadable; only a write moves an unreadable ledger aside.
    func delegationLine(containing id: String) -> DelegationLine? {
        (try? readLines())?.first { $0.member(id) != nil }
    }

    /// The line `id` would join behind `predecessor`, without writing: its existing line, or a new one
    /// seeded from the predecessor's receipt. A decision that refuses the delegation leaves no trace.
    func prospectiveLine(for id: String, after predecessor: String, now: Date = Date()) throws -> DelegationLine {
        guard ExternalDelegationReceipt.isValidID(id), ExternalDelegationReceipt.isValidID(predecessor),
              id != predecessor else { throw DelegationLineError.invalid }
        let lines: [DelegationLine]
        do { lines = try readLines() } catch {
            // Another writer may have been mid-rename; only a second failed read under the lock counts.
            lines = try withLineLock {
                do { return try readLines() } catch {
                    throw try DelegationLineError.unreadable(moveAsideUnreadableLedger(now: now))
                }
            }
        }
        if let joined = lines.first(where: { $0.member(id) != nil }) {
            guard joined.member(predecessor) != nil else { throw DelegationLineError.invalid }
            return joined
        }
        return lines.first { $0.member(predecessor) != nil }
            ?? .init(root: predecessor, members: [seedMember(predecessor)], updatedAt: now)
    }

    /// Adds `id` behind `predecessor` (see `prospectiveLine`); joining again returns the line unchanged.
    @discardableResult
    func joinDelegationLine(_ id: String, after predecessor: String, now: Date = Date()) throws -> DelegationLine {
        _ = try prospectiveLine(for: id, after: predecessor, now: now)
        return try updateLines(now: now) { lines in
            if let existing = lines.firstIndex(where: { $0.member(id) != nil }) {
                return existing
            }
            if !lines.contains(where: { $0.member(predecessor) != nil }) {
                lines.append(.init(root: predecessor, members: [seedMember(predecessor)], updatedAt: now))
            }
            guard let index = lines.firstIndex(where: { $0.member(predecessor) != nil }) else { return nil }
            lines[index].members.append(.init(delegationID: id, taskClass: nil))
            return index
        }
    }

    /// Notes the class a member's worker got; delegations outside a line are not recorded.
    func noteLineClass(id: String, taskClass: DelegationTaskClass?, now: Date = Date()) {
        try? updateMember(id, now: now) { $0.taskClass = taskClass ?? $0.taskClass }
    }

    /// Notes the lead's decisions on a member, recomputed from all of them, so a retry counts once.
    func noteLineDecisions(id: String, outcomes: [LeadHandbackDecision.Outcome], now: Date = Date()) {
        let rounds = Self.openRounds(outcomes)
        try? updateMember(id, now: now) {
            $0.changesRequested = rounds.open
            $0.accepted = rounds.accepted
        }
    }

    /// One more decision on top of the member's rounds, for a report without a handback history.
    func noteLineDecision(id: String, outcome: LeadHandbackDecision.Outcome, now: Date = Date()) {
        try? updateMember(id, now: now) {
            switch outcome {
            case .accepted: $0.changesRequested = 0
            case .changesRequested: $0.changesRequested += 1
            default: break
            }
            $0.accepted = outcome == .accepted
        }
    }

    /// Change requests since the last accepted decision, and whether the latest decision accepted.
    static func openRounds(_ outcomes: [LeadHandbackDecision.Outcome]) -> (open: Int, accepted: Bool) {
        let lastAccepted = outcomes.lastIndex(of: .accepted)
        let open = outcomes.suffix(from: lastAccepted.map { $0 + 1 } ?? 0).count(where: { $0 == .changesRequested })
        return (open, outcomes.last == .accepted)
    }

    func noteLineEscalation(id: String, brief: DelegationEscalationBrief, now: Date = Date()) throws {
        try updateMember(id, now: now) {
            $0.escalation = brief
            $0.taskClass = brief.toClass
        }
    }
}

private extension DelegationInbox {
    static let lineLog = Logger(subsystem: "TerminalCockpit", category: "delegation-lines")

    /// The rounds come from the lead's handback decisions, counted as `noteLineDecisions` counts them;
    /// without a handback the receipt's mirror decides, where accepted resets the rounds.
    func seedMember(_ id: String) -> DelegationLine.Member {
        let receipt = sessionReceipt(id: id)
        let mirrored = receipt?.cost?.leadDecision == LeadHandbackDecision.Outcome.accepted.rawValue
        let rounds: (open: Int, accepted: Bool) = handbackOutcomes(id).map(Self.openRounds)
            ?? (open: mirrored ? 0 : receipt?.cost?.correctionRounds ?? 0, accepted: mirrored)
        return .init(
            delegationID: id,
            taskClass: receipt?.jevRecommendation?.taskClass.flatMap(DelegationTaskClass.init(rawValue:))
                ?? receipt.map { DelegationEscalation.inferredClass(reasoning: $0.reasoning) },
            changesRequested: rounds.open, accepted: rounds.accepted,
        )
    }

    /// The lead's decisions on the delegation's newest handback; nil without one.
    func handbackOutcomes(_ id: String) -> [LeadHandbackDecision.Outcome]? {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return names.filter { $0.hasPrefix("lead-handback-") && $0.hasSuffix(".json") }
            .compactMap { name in
                (try? Data(contentsOf: directory.appending(path: name)))
                    .flatMap { try? decoder.decode(LeadHandbackReceipt.self, from: $0) }
            }
            .filter { $0.delegationID == id }
            .max { $0.reportedAt < $1.reportedAt }?
            .decisions.map(\.outcome)
    }

    func updateMember(_ id: String, now: Date, _ change: (inout DelegationLine.Member) -> Void) throws {
        _ = try updateLines(now: now) { lines in
            guard let line = lines.firstIndex(where: { $0.member(id) != nil }),
                  let member = lines[line].members.firstIndex(where: { $0.delegationID == id })
            else { return nil }
            change(&lines[line].members[member])
            return line
        }
    }

    /// Returns the changed line; nil from `change` writes nothing. An unreadable ledger is moved aside
    /// and reported, never overwritten.
    func updateLines(now: Date, _ change: (inout [DelegationLine]) throws -> Int?) throws -> DelegationLine {
        try withLineLock {
            let stored: [DelegationLine]
            do { stored = try readLines() } catch {
                throw try DelegationLineError.unreadable(moveAsideUnreadableLedger(now: now))
            }
            var lines = stored.filter { now.timeIntervalSince($0.updatedAt) < Self.lineRetention }
            guard let index = try change(&lines) else { throw DelegationLineError.invalid }
            lines[index].updatedAt = now
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(lines).write(to: lineLedgerURL, options: .atomic)
            return lines[index]
        }
    }

    /// A missing ledger is empty; an existing one that cannot be read or decoded throws.
    func readLines() throws -> [DelegationLine] {
        migrateLegacyLedger()
        guard FileManager.default.fileExists(atPath: lineLedgerURL.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([DelegationLine].self, from: Data(contentsOf: lineLedgerURL))
    }

    /// Moves a ledger of the old name into place once; a ledger under the new name always wins.
    func migrateLegacyLedger() {
        let manager = FileManager.default
        guard manager.fileExists(atPath: legacyLineLedgerURL.path), !manager.fileExists(atPath: lineLedgerURL.path)
        else { return }
        try? manager.moveItem(at: legacyLineLedgerURL, to: lineLedgerURL)
    }

    func moveAsideUnreadableLedger(now: Date) throws -> String {
        let stamp = Int(now.timeIntervalSince1970)
        var name = "lines-ledger.unreadable-\(stamp).json"
        // Two unreadable ledgers in the same second keep both copies.
        while FileManager.default.fileExists(atPath: directory.appending(path: name).path) {
            name = "lines-ledger.unreadable-\(stamp)-\(UUID().uuidString.prefix(8).lowercased()).json"
        }
        try FileManager.default.moveItem(at: lineLedgerURL, to: directory.appending(path: name))
        Self.lineLog.error("delegation line ledger unreadable, moved aside as \(name, privacy: .public)")
        return name
    }

    func withLineLock<Value>(_ operation: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(
            directory.appending(path: "lines-ledger.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600,
        )
        guard descriptor >= 0 else { throw DelegationLineError.busy }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw DelegationLineError.busy }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }
}
