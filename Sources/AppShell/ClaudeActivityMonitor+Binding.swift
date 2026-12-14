import CoreDomain
import Foundation

extension ClaudeActivityMonitor {
    struct ReadBinding: Equatable {
        let sessionID: SessionID
        let transcriptID: UUID
        let directory: URL
        let configurationDirectory: URL?
        let processStart: Date?
        var accountID: AccountID?
    }

    /// A pass publishes only when every tile it read is still bound as it was: a tile may switch
    /// its conversation, account or process while the reads ran, and the old reads may then not
    /// decide its status, question or replies. The next pass reads the new binding.
    nonisolated static func isCurrent(_ captured: [ReadBinding], live: [ReadBinding]) -> Bool {
        let current = Dictionary(live.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
        return captured.allSatisfy { current[$0.sessionID] == $0 }
    }
}
