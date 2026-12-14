import CoreDomain
import Foundation

/// What a failed worker-report authorization means for its waiting entry (TerminalCockpit#149).
/// `SessionInputNotWanted` was a plain wait: every queue pass re-ran the full check and logged
/// INPUT_NOT_WANTED and INPUT_NOT_READY again (receipt 76917B54, 22.11.2026: 298 lines in 52 minutes).
/// The report may still be rightful (a drifted binding, TerminalCockpit#148), so it is never dropped:
/// it waits behind a growing backoff, and each code is logged once per site and receipt.
@MainActor
enum CockpitReportDeliveryOutcome {
    static var backoff = ReportDeliveryBackoff()
    /// Last diagnostic code per site and receipt; a pass that repeats it logs nothing.
    static var logged = DiagnosticCodeMemory()

    static let waitDetail = "Reportzustellung wartet auf ihren ursprünglichen Parent und eine gültige Freigabe."

    /// While a refused report's backoff runs, it waits without a new check and without a log line.
    static func hold(_ receipt: NativeInstructionReceipt, now: Date = Date()) -> NativeInstructionReadiness? {
        guard backoff.holds(receipt.receiptID, now: now) else { return nil }
        return .wait(waitDetail + " [" + CockpitNativeDeliveryDiagnostic.Failure.inputNotWanted.rawValue + "]")
    }

    /// The readiness probe's "native input waits" line: once per reason and receipt, not once per pass.
    static func logsWait(_ reason: String, _ receiptID: UUID) -> Bool {
        logged.shouldLog(reason, key: "waits:" + receiptID.uuidString)
    }

    /// Every failure stays a wait; a refusal also starts or doubles its receipt's backoff.
    static func readiness(after error: Error, receiptID: UUID, now: Date = Date()) -> NativeInstructionReadiness {
        if error is SessionInputNotWanted {
            backoff.recordRefusal(receiptID, now: now)
        }
        return .wait(waitDetail + " [" + CockpitNativeDeliveryDiagnostic.code(for: error) + "]")
    }
}

extension CockpitNativeDeliveryDiagnostic {
    /// True when this site's code for the receipt changed; the first occurrence stays visible. A begun
    /// send's failure is its one decisive line (the catch then settles it `unknown`) and always logs.
    static func shouldRecord(_ site: Site, code: String, receiptID: UUID) -> Bool {
        let begun = NativeInstructionJournal.shared.records.values.contains {
            $0.receipt.receiptID == receiptID && $0.receipt.phase != .waiting
        }
        return begun
            || CockpitReportDeliveryOutcome.logged.shouldLog(code, key: site.rawValue + ":" + receiptID.uuidString)
    }
}

/// Per-receipt retry delay after a refusal: 30 s, doubled up to 30 min. In memory only, so a restart
/// (a new build) checks again at once. Bounded: the oldest receipt falls out first.
struct ReportDeliveryBackoff {
    static let initialDelay: TimeInterval = 30
    static let maximumDelay: TimeInterval = 30 * 60
    static let defaultCapacity = 256

    let capacity: Int
    private(set) var entries: [UUID: (due: Date, delay: TimeInterval)] = [:]
    private var order: [UUID] = []

    init(capacity: Int = Self.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    func holds(_ receiptID: UUID, now: Date) -> Bool {
        entries[receiptID].map { now < $0.due } ?? false
    }

    func delay(for receiptID: UUID) -> TimeInterval? {
        entries[receiptID]?.delay
    }

    @discardableResult
    mutating func recordRefusal(_ receiptID: UUID, now: Date) -> TimeInterval {
        let delay = entries[receiptID].map { min($0.delay * 2, Self.maximumDelay) } ?? Self.initialDelay
        if entries[receiptID] == nil {
            order.append(receiptID)
            if order.count > capacity {
                entries.removeValue(forKey: order.removeFirst())
            }
        }
        entries[receiptID] = (now.addingTimeInterval(delay), delay)
        return delay
    }
}

/// Remembers the last logged code per key, with a fixed bound: the oldest key falls out first, so the
/// memory never grows with the number of receipts. Up to four keys per receipt (three sites, `waits:`).
struct DiagnosticCodeMemory {
    static let defaultCapacity = 1024

    let capacity: Int
    private(set) var codes: [String: String] = [:]
    private var order: [String] = []

    init(capacity: Int = Self.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// True when `code` differs from what `key` logged last; records it.
    mutating func shouldLog(_ code: String, key: String) -> Bool {
        guard codes[key] != code else { return false }
        if codes[key] == nil {
            order.append(key)
            if order.count > capacity {
                codes.removeValue(forKey: order.removeFirst())
            }
        }
        codes[key] = code
        return true
    }
}
