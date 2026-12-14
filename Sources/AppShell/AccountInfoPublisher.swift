import CockpitInboxFeature
import Foundation

/// The account info file `cockpit_accounts` reads: "…/Terminal Cockpit/Session Insight/account-info.json",
/// beside the session snapshot, owner-only like it. It holds only `AccountInfoSnapshot.agentExport`,
/// so neither a key nor an e-mail address reaches the helper. The reader is
/// `TerminalCockpitMemoryServer/AccountInfoTools.swift`, which keeps the same relative path.
struct AccountInfoPublisher {
    static let relativePath = "Session Insight/account-info.json"
    /// The helper treats an older file as stale; a write at least this often keeps an unchanged one fresh.
    static let rewriteInterval: TimeInterval = 5 * 60

    let file: URL

    init(file: URL) {
        self.file = file
    }

    init(inbox: DelegationInbox) {
        file = inbox.directory.deletingLastPathComponent()
            .appending(path: Self.relativePath, directoryHint: .notDirectory)
    }

    struct Document: Codable, Equatable {
        let writtenAt: Date
        let accounts: [AccountInfoSnapshot]
    }

    func write(_ snapshots: [AccountInfoSnapshot], writtenAt: Date) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try Self.encoded(Document(writtenAt: writtenAt, accounts: snapshots)).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func encoded(_ document: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }

    static func decoded(_ data: Data) -> Document? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(Document.self, from: data)
    }

    // MARK: Change detection (main actor: one publisher per app)

    @MainActor private static var lastWritten: [AccountInfoSnapshot]?
    @MainActor private static var lastWrittenAt = Date.distantPast
    /// The write in flight; the next one waits for it.
    @MainActor static var lastWrite: Task<Void, Never>?

    /// The build time alone is no change; anything else is, and so is the rewrite interval.
    @MainActor static func shouldWrite(_ snapshots: [AccountInfoSnapshot], now: Date) -> Bool {
        lastWritten.map(comparable) != comparable(snapshots)
            || now.timeIntervalSince(lastWrittenAt) >= rewriteInterval
    }

    /// Writes off the main actor, one write after the other: an older snapshot finishing last would
    /// put old facts back. Returns whether the file was written.
    @MainActor static func writeDetached(_ snapshots: [AccountInfoSnapshot], writtenAt now: Date) async -> Bool {
        let previous = lastWrite
        let write = Task.detached(priority: .utility) { () -> Bool in
            await previous?.value
            return (try? AccountInfoPublisher(inbox: .standard).write(snapshots, writtenAt: now)) != nil
        }
        lastWrite = Task { _ = await write.value }
        return await write.value
    }

    @MainActor static func recordWrite(_ snapshots: [AccountInfoSnapshot], at now: Date) {
        lastWritten = snapshots
        lastWrittenAt = now
    }

    private static func comparable(_ snapshots: [AccountInfoSnapshot]) -> [AccountInfoSnapshot] {
        snapshots.map {
            var copy = $0
            copy.capturedAt = .distantPast
            return copy
        }
    }
}
