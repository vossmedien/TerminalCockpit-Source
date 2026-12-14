import Foundation

/// One decoded delegation file of the completion observation, before its time-dependent sorting.
enum CompletionObservationFile: Sendable {
    case handback(LeadHandbackReceipt)
    case request(DelegationRequest)
    case receipt(ExternalDelegationReceipt)
}

extension DelegationInbox {
    /// Listing kind of the decoded completion files in `InboxListingCache`.
    static let completionObservationKind = "completion-observation"

    /// Every caller decoded the observation on its own: with 4,835 files each pass took an `lstat`
    /// per receipt and two attribute reads per pending report (1910: ~360 samples in
    /// `readCompletionObservation`, TC#90). The decoded files now stand for one listing revision of
    /// the inbox, as the other receipt kinds already do; every write publishes by rename, so an
    /// unchanged directory holds the same files. Classification stays per call, because whether
    /// ended work counts as stalled depends on the current time.
    func readCompletionObservation() throws -> DelegationCompletionObservation {
        guard FileManager.default.fileExists(atPath: directory.path) else { return .init() }
        let files = try InboxListingCache.shared.receipts(in: directory, kind: Self.completionObservationKind) {
            try readCompletionFiles()
        }
        var result = DelegationCompletionObservation()
        result.reports = pendingReports().map(\.report)
        for file in files {
            switch file {
            case let .handback(handback) where handback.needsAttention: result.handbacks.append(handback)
            case let .handback(handback): result.settledHandbacks.append(handback)
            case let .request(request): result.requests.append(request)
            case let .receipt(receipt): result.include(receipt)
            }
        }
        // Oldest undecided work first; follow-up delivery remains visible after a decision.
        result.handbacks.sort {
            if ($0.decision == nil) != ($1.decision == nil) {
                return $0.decision == nil
            }
            return $0.reportedAt == $1.reportedAt ? $0.reportFile < $1.reportFile : $0.reportedAt < $1.reportedAt
        }
        return result
    }

    /// Board evidence must see corrections even when an unrelated request or worker receipt cannot be read.
    /// A broken handback still throws: it might contain the newest revision of the worker being checked.
    public func latestLeadHandbacks() async throws -> [String: LeadHandbackReceipt] {
        try await Task.detached(priority: .utility) {
            let handbacks: [LeadHandbackReceipt] = try InboxListingCache.shared.receipts(
                in: directory, kind: "lead-handbacks",
            ) {
                try readCompletionFiles(handbacksOnly: true).compactMap {
                    guard case let .handback(receipt) = $0 else { return nil }
                    return receipt
                }
            }
            return Dictionary(handbacks.map { ($0.delegationID, $0) }, uniquingKeysWith: {
                $0.reportedAt < $1.reportedAt ? $1 : $0
            })
        }.value
    }

    private func readCompletionFiles(handbacksOnly: Bool = false) throws -> [CompletionObservationFile] {
        let names = try InboxListingCache.shared.names(in: directory)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var files: [CompletionObservationFile] = []
        for name in names where name.hasSuffix(".json") {
            if name.hasPrefix("lead-handback-") {
                let handback: LeadHandbackReceipt? = try read(directory.appending(path: name), decoder: decoder)
                files += handback.map { [.handback($0)] } ?? []
                continue
            }
            if handbacksOnly {
                continue
            }
            let request = ["request-", DelegationInbox.planningPrefix, DelegationInbox.replanningPrefix]
                .contains { name.hasPrefix($0) }
            guard request || name.hasPrefix("delegation-") else { continue }
            let url = directory.appending(path: name)
            if request {
                let value: DelegationRequest? = try read(url, decoder: decoder)
                files += value.map { [.request($0)] } ?? []
            } else if let receipt = try readReceipt(url, name: name, decoder: decoder) {
                files.append(.receipt(receipt))
            }
        }
        return files
    }

    /// Nil for another writer's file in the receipts' name space (`isReceiptCandidate`).
    private func readReceipt(_ url: URL, name: String, decoder: JSONDecoder) throws -> ExternalDelegationReceipt? {
        do { return try read(url, decoder: decoder) } catch where !Self.isReceiptCandidate(url, name: name) {
            return nil
        }
    }

    private func read<Value: Decodable & Sendable>(_ url: URL, decoder: JSONDecoder) throws -> Value? {
        // Reuse the inbox's inode/size/mtime cache; unchanged historical receipts are not decoded each tick.
        let value: Value? = try InboxReceiptCache.shared.value(at: url) {
            try decoder.decode(Value.self, from: Data(contentsOf: $0))
        }
        guard value != nil || !FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileReadUnknown)
        }
        return value
    }
}
