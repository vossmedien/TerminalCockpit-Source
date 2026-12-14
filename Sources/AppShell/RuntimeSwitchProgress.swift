import CockpitInboxFeature
import Foundation

/// The live receipt of an external switch while it runs: queued behind another batch, the tiles in
/// handover (a running tile waits for its target to take the package), the lines so far. Each write
/// also renews the `running` claim, so a long batch does not read `unknown` after its running limit.
@MainActor
final class RuntimeSwitchProgress {
    private let requestID: String
    private let total: Int
    private let inbox: DelegationInbox
    private var lines: [String] = []
    private var receipts: [BulkRuntimeControlReceipt] = []
    private var active: [String] = []
    private var queued: String?
    private var applied = 0
    private var pending: Task<Void, Never>?

    init(requestID: String, total: Int, inbox: DelegationInbox = .standard) {
        self.requestID = requestID
        self.total = total
        self.inbox = inbox
    }

    func waiting(_ line: String) {
        queued = line
        write()
    }

    func began(_ name: String) {
        queued = nil
        active.append(name)
        write()
    }

    func received(_ receipt: BulkRuntimeControlReceipt, line: String) {
        receipts.append(receipt)
        if receipt.outcome == .applied {
            applied += 1
        }
        if let name = active.first(where: { line.hasPrefix($0 + ":") }) {
            active.removeAll { $0 == name }
        }
        lines.append(line)
        write()
    }

    var finishedLines: [String] {
        guard !receipts.isEmpty else { return lines }
        return lines + [Self.verdictLine(receipts: receipts, applied: applied, total: total)]
    }

    /// Explicit caller verdict on whether the switch took effect (`gegriffen`) or not (`nicht gegriffen`)
    /// with its concrete reason (TC#249).
    static func verdictLine(receipts: [BulkRuntimeControlReceipt], applied: Int, total: Int) -> String {
        if total > 0, applied == total {
            return "Ergebnis: Wechsel gegriffen (\(applied) von \(total))."
        }
        let reasons = receipts.compactMap { failureReason(for: $0.outcome) }
        let detail = reasons.isEmpty ? "keine Kachel umgestellt" : reasons.joined(separator: "; ")
        if applied > 0 {
            return "Ergebnis: Wechsel teilweise gegriffen (\(applied) von \(total)) – Grund: \(detail)."
        }
        return "Ergebnis: Wechsel nicht gegriffen (\(applied) von \(total)) – Grund: \(detail)."
    }

    private static func failureReason(for outcome: BulkRuntimeControlReceipt.Outcome) -> String? {
        switch outcome {
        case .applied: nil
        case .unchanged: "unverändert"
        case let .failed(message), let .unconfirmed(message): message
        case .cancelled: "nicht ausgeführt (gestoppt oder abgebrochen)"
        }
    }

    /// What the status shows while the request runs.
    var snapshot: [String] {
        var shown = lines
        if let queued {
            shown.append(queued)
        }
        if !active.isEmpty {
            shown.append(
                "Läuft: \(active.joined(separator: ", ")) (wartet auf Turnende bzw. Kontextübernahme im Ziel).",
            )
        } else if shown.isEmpty, total > 0 {
            shown.append(
                "Läuft: wartet auf Turnende bzw. Kontextübernahme im Ziel (\(total) \(total == 1 ? "Ziel" : "Ziele")).",
            )
        }
        return shown
    }

    private func write() {
        let result = RuntimeSwitchResult(
            requestID: requestID, applied: applied, total: total, lines: snapshot, phase: .running,
            claimant: .current(),
        )
        let inbox = inbox, previous = pending
        // In order, so a late progress line never overwrites a newer one or the final result.
        pending = Task.detached(priority: .utility) {
            await previous?.value
            try? inbox.record(result)
        }
    }

    /// Before the final result is written.
    func flush() async {
        await pending?.value
    }
}
