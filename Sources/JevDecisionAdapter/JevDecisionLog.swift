import CoreDomain
import Foundation

/// The shadow log as JSON lines: one line per verdict, one per later outcome. Local only, owner-readable,
/// rotated at a fixed size; excerpts are redacted before they reach it.
public actor JevDecisionLog: DecisionEvidenceLogging {
    private struct UsageLedger: Codable {
        let day: Date
        var attempts: [DecisionUsageAttempt]
    }

    private enum Line: Codable {
        case record(DecisionRecord)
        case settle(id: UUID, outcome: String, at: Date, source: DecisionOutcomeSource?)
        case effect(id: UUID, evidence: DecisionEffect)
        case usageAttempt(DecisionUsageAttempt)
        case usageCost(id: UUID, costUSD: Double)
    }

    static let rotationBytes = 16 * 1024 * 1024
    private let fileURL: URL
    private let usageURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(directory: URL) {
        fileURL = directory.appending(path: "decisions.jsonl")
        usageURL = directory.appending(path: "decision-usage.json")
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    public var url: URL {
        fileURL
    }

    public func append(_ record: DecisionRecord) {
        write(.record(record))
    }

    public func settle(id: UUID, outcome: String, at: Date) {
        write(.settle(id: id, outcome: outcome, at: at, source: nil))
    }

    public func settle(id: UUID, outcome: String, source: DecisionOutcomeSource, at: Date) {
        write(.settle(id: id, outcome: outcome, at: at, source: source))
    }

    public func recordEffect(id: UUID, effect: DecisionEffect) {
        write(.effect(id: id, evidence: effect))
    }

    public func appendUsageAttempt(_ attempt: DecisionUsageAttempt) async {
        write(.usageAttempt(attempt))
        var ledger = usageLedger(for: attempt.at)
        ledger.attempts.removeAll { $0.id == attempt.id }
        ledger.attempts.append(attempt)
        writeUsageLedger(ledger)
    }

    public func reportUsageCost(id: UUID, costUSD: Double) async {
        write(.usageCost(id: id, costUSD: max(costUSD, 0)))
        var ledger = usageLedger(for: Date())
        if let index = ledger.attempts.firstIndex(where: { $0.id == id }) {
            ledger.attempts[index].reportedCostUSD = max(costUSD, 0)
            writeUsageLedger(ledger)
        }
    }

    public func records(since: Date) -> [DecisionRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        var records: [UUID: DecisionRecord] = [:]
        var order: [UUID] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let entry = try? decoder.decode(Line.self, from: Data(line)) else { continue }
            switch entry {
            case let .record(record) where record.at >= since:
                if records[record.id] == nil {
                    order.append(record.id)
                }
                records[record.id] = record
            case let .settle(id, outcome, at, source):
                records[id]?.outcome = outcome
                records[id]?.outcomeAt = at
                records[id]?.outcomeSource = source
            case let .effect(id, evidence):
                let effects = adding(evidence, to: records[id]?.effects)
                records[id]?.effects = effects
            case .usageAttempt, .usageCost:
                continue
            case .record:
                continue
            }
        }
        return order.compactMap { records[$0] }
    }

    private func adding(_ evidence: DecisionEffect, to existing: [DecisionEffect]?) -> [DecisionEffect] {
        var effects = existing ?? []
        if !effects.contains(where: { $0.id == evidence.id }) {
            effects.append(evidence)
        }
        return effects
    }

    public func usageAttempts(since: Date) async -> [DecisionUsageAttempt] {
        let day = Calendar.current.startOfDay(for: since)
        guard let ledger = readUsageLedger().first, ledger.day == day else {
            let bootstrapped = UsageLedger(day: day, attempts: detailUsageAttempts(since: day))
            writeUsageLedger(bootstrapped)
            return bootstrapped.attempts
        }
        return ledger.attempts
    }

    private func detailUsageAttempts(since: Date) -> [DecisionUsageAttempt] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        var attempts: [UUID: DecisionUsageAttempt] = [:]
        var order: [UUID] = []
        func add(_ attempt: DecisionUsageAttempt) {
            if attempts[attempt.id] == nil {
                order.append(attempt.id)
            }
            attempts[attempt.id] = attempt
        }
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let entry = try? decoder.decode(Line.self, from: Data(line)) else { continue }
            switch entry {
            case let .usageAttempt(attempt) where attempt.at >= since:
                add(attempt)
            case let .usageCost(id, costUSD):
                attempts[id]?.reportedCostUSD = max(costUSD, 0)
            case let .record(record) where record.at >= since && record.attemptID == nil:
                add(.init(id: record.id, at: record.at, reportedCostUSD: max(record.costUSD, 0)))
            default:
                continue
            }
        }
        return order.compactMap { attempts[$0] }
    }

    private func usageLedger(for date: Date) -> UsageLedger {
        let day = Calendar.current.startOfDay(for: date)
        guard let ledger = readUsageLedger().first, ledger.day == day else {
            let bootstrapped = UsageLedger(day: day, attempts: detailUsageAttempts(since: day))
            writeUsageLedger(bootstrapped)
            return bootstrapped
        }
        return ledger
    }

    private func readUsageLedger() -> [UsageLedger] {
        guard let data = try? Data(contentsOf: usageURL),
              let ledger = try? decoder.decode(UsageLedger.self, from: data)
        else { return [] }
        return [ledger]
    }

    private func writeUsageLedger(_ ledger: UsageLedger) {
        guard let data = try? encoder.encode(ledger) else { return }
        let manager = FileManager.default
        try? manager.createDirectory(
            at: usageURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        try? data.write(to: usageURL, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: usageURL.path)
    }

    private func write(_ line: Line) {
        guard var data = try? encoder.encode(line) else { return }
        data.append(UInt8(ascii: "\n"))
        let manager = FileManager.default
        try? manager.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        rotateIfNeeded(manager)
        if !manager.fileExists(atPath: fileURL.path) {
            manager.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    private func rotateIfNeeded(_ manager: FileManager) {
        guard let size = (try? manager.attributesOfItem(atPath: fileURL.path))?[.size] as? Int,
              size > Self.rotationBytes
        else { return }
        let previous = fileURL.deletingPathExtension().appendingPathExtension("previous.jsonl")
        try? manager.removeItem(at: previous)
        try? manager.moveItem(at: fileURL, to: previous)
    }
}
