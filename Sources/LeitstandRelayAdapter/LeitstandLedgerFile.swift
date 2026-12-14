import Foundation
import LeitstandFeature
import OSLog

/// The command ledger's file (ADR 0064 point 6). An entry must be on disk before its command runs, so the
/// write is synchronous: a few hundred bytes at the rate a person presses buttons, never per tick.
public struct LeitstandLedgerFile: LeitstandLedgerStore {
    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "leitstand")
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() -> Data? {
        try? Data(contentsOf: url)
    }

    public func save(_ data: Data) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            )
            try data.write(to: url, options: .atomic)
        } catch {
            // Without the file a repeated command id is still refused while the app runs.
            Self.logger.error("command ledger not written: \(error.localizedDescription, privacy: .public)")
        }
    }
}
