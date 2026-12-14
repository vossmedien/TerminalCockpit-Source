import Foundation

/// The latest native cumulative estimate for one conversation, including any resumed history.
/// This is neither account spend nor a credit balance. Never add successive results together.
public struct ClaudeAPICostSnapshot: Equatable, Sendable {
    public let accountID: UUID
    public let sessionID: UUID
    public let totalUSD: Decimal
    public let capturedAt: Date

    public init?(json: Data) {
        guard let record = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let account = record["account_id"] as? String, let accountID = UUID(uuidString: account),
              let session = record["session_id"] as? String, let sessionID = UUID(uuidString: session),
              let amount = record["total_cost_usd"] as? String,
              amount.range(of: #"^\d+(\.\d+)?([eE][+-]?\d+)?$"#, options: .regularExpression) != nil,
              let total = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")),
              !total.isNaN, total >= 0,
              let timestamp = record["captured_at"] as? Double, timestamp.isFinite, timestamp > 0
        else { return nil }
        self.accountID = accountID
        self.sessionID = sessionID
        totalUSD = total
        capturedAt = Date(timeIntervalSince1970: timestamp)
    }

    public static func url(
        accountID: UUID, sessionID: UUID, directory: URL = ClaudeUsageBridge.directory,
    ) -> URL {
        directory.appendingPathComponent("api-cost-\(accountID.uuidString)-\(sessionID.uuidString).json")
    }

    /// A file unchanged since its last read is not decoded again.
    static let cache = ClaudeFileValueCache<ClaudeAPICostSnapshot>()

    /// Only small app-owned metadata files; no transcript, credential or billing-console reads.
    public static func readLatestByAccount(directory: URL = ClaudeUsageBridge.directory) -> [UUID: Self] {
        // Names only: the directory also holds thousands of per-tile files, which must not be stat'ed.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var latest: [UUID: Self] = [:]
        for name in names where name.hasPrefix("api-cost-") && name.hasSuffix(".json") {
            let file = directory.appending(path: name)
            guard let snapshot = cache.value(at: file, decode: { status in
                guard status.size <= 4096, let data = try? Data(contentsOf: file), let snapshot = Self(json: data),
                      file.lastPathComponent == url(
                          accountID: snapshot.accountID, sessionID: snapshot.sessionID, directory: directory,
                      ).lastPathComponent
                else { return nil }
                return snapshot
            })
            else { continue }
            if latest[snapshot.accountID].map({ $0.capturedAt < snapshot.capturedAt }) ?? true {
                latest[snapshot.accountID] = snapshot
            }
        }
        return latest
    }
}
