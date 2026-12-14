import Foundation

/// Which tiles run on another Mac (ADR 0063), so a restart reattaches them there instead of
/// starting a second process here. One file per tile, readable only by the user; it holds the
/// relay token of that session but never a command's environment.
public struct RemoteSessionRecord: Codable, Equatable, Sendable {
    public let tileID: UUID
    public let site: String
    public let key: String
    public let token: String
    public let workspace: RemoteWorkspaceSync.Workspace
    /// Folders the transcript mirror pulls.
    public private(set) var mirroredFolders: [String]
    public let createdAt: Date
    /// Absent in records of stage 1, which are all Claude sessions.
    public var runtime: RemoteRuntime?
    /// The CLI, `PATH` and `TMPDIR` there at placement, so app lookups need no probe (OpenCode).
    public var executable: String?
    public var path: String?
    public var temporaryDirectory: String?
    /// What the way back last saw there; a change of it is told to the lead once.
    public var returned: RemoteWorkspaceSync.Returned?

    public init(
        tileID: UUID, site: String, key: String, token: String, workspace: RemoteWorkspaceSync.Workspace,
        mirroredFolders: [String], createdAt: Date = Date(),
    ) {
        self.tileID = tileID
        self.site = site
        self.key = key
        self.token = token
        self.workspace = workspace
        self.mirroredFolders = mirroredFolders
        self.createdAt = createdAt
    }

    /// The record once the tile starts again with `folders`: a runtime switch names a new conversation,
    /// often under another account's folder, whose transcript proves the switch here (TC#167). Its
    /// folders come first; the earlier ones stay, since nothing mirrored is ever given up.
    public func mirroring(_ folders: [String]) -> Self {
        var copy = self
        copy.mirroredFolders = folders + mirroredFolders.filter { !folders.contains($0) }
        return folders.allSatisfy(mirroredFolders.contains) ? self : copy
    }
}

public struct RemoteSessionRegistry: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static var standard: Self {
        Self(directory: URL(fileURLWithPath: NSHomeDirectory())
            .appending(
                path: "Library/Application Support/Terminal Cockpit/RemoteSessions",
                directoryHint: .isDirectory,
            ))
    }

    public func record(for tileID: UUID) -> RemoteSessionRecord? {
        guard let data = try? Data(contentsOf: file(tileID)) else { return nil }
        return try? JSONDecoder().decode(RemoteSessionRecord.self, from: data)
    }

    public func all() -> [RemoteSessionRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(RemoteSessionRecord.self, from: $0) }
        }
    }

    public func save(_ record: RemoteSessionRecord) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let target = file(record.tileID)
        try encoder.encode(record).write(to: target, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    public func remove(_ tileID: UUID) {
        try? FileManager.default.removeItem(at: file(tileID))
    }

    private func file(_ tileID: UUID) -> URL {
        directory.appending(path: tileID.uuidString + ".json")
    }

    /// A random token for one session's relay.
    public static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0 ..< 4).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
    }
}
