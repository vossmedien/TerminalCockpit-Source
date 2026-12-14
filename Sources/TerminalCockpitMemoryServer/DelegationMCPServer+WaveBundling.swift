import CockpitInboxFeature
import CoreDomain
import Foundation

/// #353: the helper keeps a small ledger of its session's delegations beside the inbox (`WaveBundling/`),
/// because a receipt holds neither ticket nor owned files nor mode. It feeds the bundling hint of
/// `cockpit_delegate` and the mode line of `cockpit_delegation_status`. Limits: only delegations issued
/// through this helper's inbox are known; a failed ledger write only loses the hint, never the delegation.
struct WaveBundlingLedger {
    static let retention: TimeInterval = 7 * 24 * 3600
    let directory: URL

    init(inbox: DelegationInbox) {
        directory = inbox.directory.deletingLastPathComponent()
            .appending(path: "WaveBundling", directoryHint: .isDirectory)
    }

    func entries(of requester: String) -> [WaveBundlingCandidate] {
        guard let url = file(for: requester) else { return [] }
        return read(url)
    }

    /// Every entry of every session, for the project's wave share.
    func allEntries() -> [WaveBundlingCandidate] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.flatMap { read(directory.appending(path: $0)) }
    }

    func append(_ entry: WaveBundlingCandidate, now: Date = Date()) {
        guard let url = file(for: entry.requester) else { return }
        let kept = read(url).filter { now.timeIntervalSince($0.createdAt) <= Self.retention && $0.id != entry.id }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? encoder.encode(kept + [entry]).write(to: url, options: .atomic)
    }

    private func file(for requester: String) -> URL? {
        guard !requester.isEmpty, requester.count <= 64,
              requester.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return directory.appending(path: "wave-\(requester).json")
    }

    private func read(_ url: URL) -> [WaveBundlingCandidate] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([WaveBundlingCandidate].self, from: Data(contentsOf: url))) ?? []
    }
}

extension DelegationMCPServer {
    /// Records the accepted request and returns the bundling note for it, or an empty text.
    func waveBundlingNote(for request: DelegationRequest) -> String {
        // One spelling per session: `source_session_id` is accepted in any case.
        guard let requester = request.sessionID?.lowercased() else { return "" }
        let ledger = WaveBundlingLedger(inbox: inbox)
        // The requested mode is authoritative; several tickets without `swarm_wave` still run as Mode B.
        let isWave = request.executionMode == .swarmWave
        let entry = WaveBundlingCandidate(
            id: request.id, tickets: request.allBoardIssues, isWave: isWave, executionMode: request.executionMode,
            ownedFiles: request.contract?.ownedFiles ?? [], createdAt: request.createdAt, requester: requester,
            repo: request.targetProject ?? request.workingDirectory,
        )
        let open = ledger.entries(of: requester).filter { candidate in
            guard let receipt = inbox.sessionReceipt(id: candidate.id) else { return false }
            return receipt.supersededBy == nil
                && ![.reported, .declined, .ended, .failedStart, .forwarded].contains(receipt.state)
        }
        ledger.append(entry)
        guard let advice = WaveBundlingAdvice.advise(new: entry, recent: open, now: request.createdAt) else {
            return ""
        }
        return " " + advice.text
    }

    /// Mode, ticket count of a wave and the project's wave share of the last 7 days, when the ledger knows the
    /// delegation.
    func waveStatusFields(for receipt: ExternalDelegationReceipt, now: Date = Date()) -> [String: Any] {
        guard let requester = receipt.requesterSessionID?.lowercased(),
              let entry = WaveBundlingLedger(inbox: inbox).entries(of: requester).first(where: { $0.id == receipt.id })
        else { return [:] }
        var fields: [String: Any] = ["executionMode": entry.effectiveExecutionMode.rawValue]
        if entry.effectiveExecutionMode == .swarmWave {
            fields["waveTickets"] = entry.tickets.count
        }
        let project = WaveBundlingLedger(inbox: inbox).allEntries().filter {
            $0.repo == entry.repo && now.timeIntervalSince($0.createdAt) <= 7 * 24 * 3600
        }
        let waves = project.filter(\.isWave).count
        let percent = project.isEmpty ? 0 : waves * 100 / project.count
        fields["waveShare7d"] = "\(waves) von \(project.count) Delegationen (\(percent) %)"
        return fields
    }
}
