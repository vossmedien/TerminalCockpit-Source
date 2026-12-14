import CryptoKit
import Foundation

public extension ClaudeHandoffArchive {
    enum TranscriptAvailability: Equatable, Sendable {
        case present
        case restored
        case gone
    }

    /// Makes sure a conversation can be resumed. A transcript that left the configuration directory
    /// (31.10.2026: 92 project folders under `~/.claude/projects` lost theirs in one go) comes back
    /// from the newest handoff archive that proves it is this conversation in this working directory.
    /// A tile moved to another account left its transcript in the old one (31.10.2026: 72 sessions,
    /// 16 of them project leads). Of both copies the longer one comes back: a transcript only grows.
    /// A tile moved out of a removed folder (a worker worktree) left it under that folder's name:
    /// `formerWorkingDirectories` names the folders this tile ran this conversation in (TC#99).
    /// An existing transcript is never replaced. The new file date keeps retention from taking it again.
    static func ensureTranscript(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
        formerWorkingDirectories: [URL] = [], archives: URL = archiveRoot,
    ) -> TranscriptAvailability {
        guard !ClaudeTranscriptStore.transcriptExists(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        ) else { return .present }
        let archived = archivedDirectories(sessionID: sessionID, archives: archives).lazy.compactMap {
            verifiedTranscript(in: $0, sessionID: sessionID, workingDirectory: workingDirectory)
        }.first
        let otherAccount = transcriptInOtherAccount(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        let formerFolder = transcriptInFormerFolder(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
            folders: formerWorkingDirectories,
        )
        guard let source = [archived, otherAccount, formerFolder].compactMap(\.self).max(by: { $0.count < $1.count })
        else { return .gone }
        let target = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        return (try? place(source, at: target)) == nil ? .gone : .restored
    }

    static var archiveRoot: URL {
        newDestination().deletingLastPathComponent()
    }
}

private extension ClaudeHandoffArchive {
    struct RestoreManifest: Decodable {
        let sessionID: String
        let workingDirectory: String
        let files: [ArchiveFile]
    }

    /// The newest transcript of this conversation in this folder under a sibling account. Only read,
    /// the old account keeps its copy.
    static func transcriptInOtherAccount(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
    ) -> Data? {
        guard let configurationDirectory else { return nil }
        let accounts = configurationDirectory.deletingLastPathComponent().deletingLastPathComponent()
        let siblings = (try? FileManager.default.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil))
        return (siblings ?? [])
            .map { $0.appendingPathComponent(configurationDirectory.lastPathComponent) }
            .filter { $0.standardizedFileURL.path != configurationDirectory.standardizedFileURL.path }
            .map {
                ClaudeTranscriptStore.transcriptURL(
                    sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: $0,
                )
            }
            .compactMap { url in
                (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    .map { (url: url, modified: $0) }
            }
            .sorted { $0.modified > $1.modified }
            .lazy.compactMap { candidate in
                (try? Data(contentsOf: candidate.url)).flatMap {
                    !$0.isEmpty && belongsToSession($0, sessionID: sessionID) ? $0 : nil
                }
            }.first
    }

    /// The longest transcript of this conversation under a folder the tile ran it in before, in the
    /// same account. Only read: the old folder keeps its copy.
    static func transcriptInFormerFolder(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?, folders: [URL],
    ) -> Data? {
        let current = Set(ClaudeTranscriptStore.folderNames(for: workingDirectory))
        return folders
            .filter { current.isDisjoint(with: ClaudeTranscriptStore.folderNames(for: $0)) }
            .compactMap { folder in
                let url = ClaudeTranscriptStore.transcriptURL(
                    sessionID: sessionID, workingDirectory: folder, configurationDirectory: configurationDirectory,
                )
                return (try? Data(contentsOf: url)).flatMap {
                    !$0.isEmpty && belongsToSession($0, sessionID: sessionID) ? $0 : nil
                }
            }
            .max { $0.count < $1.count }
    }

    /// Archives of this conversation, newest first; their names end in the export time.
    static func archivedDirectories(sessionID: UUID, archives: URL) -> [URL] {
        let manager = FileManager.default
        let prefix = "claude-handoff-\(sessionID.uuidString.lowercased())-"
        let batches = (try? manager.contentsOfDirectory(at: archives, includingPropertiesForKeys: nil)) ?? []
        return batches
            .flatMap { (try? manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
            .sorted {
                let exported = { (url: URL) in Int(url.lastPathComponent.dropFirst(prefix.count)) ?? 0 }
                return exported($0) > exported($1)
            }
    }

    /// An archive counts only when its manifest names this conversation and folder, its hash holds
    /// and the records themselves belong to the conversation.
    static func verifiedTranscript(in archive: URL, sessionID: UUID, workingDirectory: URL) -> Data? {
        guard let manifest = (try? Data(contentsOf: archive.appendingPathComponent("manifest.json")))
            .flatMap({ try? JSONDecoder().decode(RestoreManifest.self, from: $0) }),
            UUID(uuidString: manifest.sessionID) == sessionID,
            URL(fileURLWithPath: manifest.workingDirectory).standardizedFileURL.path
            == workingDirectory.standardizedFileURL.path,
            let recorded = manifest.files.first(where: { $0.archivedPath == "transcript.jsonl" }),
            let data = try? Data(contentsOf: archive.appendingPathComponent("transcript.jsonl")),
            !data.isEmpty, belongsToSession(data, sessionID: sessionID),
            SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == recorded.sha256
        else { return nil }
        return data
    }

    /// Complete or not at all, and a move refuses a target that appeared in the meantime.
    static func place(_ data: Data, at target: URL) throws {
        let folder = target.deletingLastPathComponent()
        try createDestinationDirectoryIfNeeded(folder)
        let partial = folder.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).partial")
        try write(data, to: partial)
        do {
            try FileManager.default.moveItem(at: partial, to: target)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }
}
