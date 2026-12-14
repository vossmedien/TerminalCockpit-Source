import CryptoKit
import Foundation

/// A private, immutable-on-success copy of one Claude Code session for a later Codex handoff.
public enum ClaudeHandoffArchive {
    public struct Result: Equatable, Sendable {
        public let archiveDirectory: URL
        public let manifestURL: URL
        public let instructionsURL: URL
        public let conversationURL: URL
        public let messageCount: Int
        public let goalCondition: String?
        public let pendingQuestion: String?
        public let hasActiveGoal: Bool
        public let isGoalPaused: Bool
        public let isUsageLimited: Bool
        public let achievedGoal: String?
        public let recentMessages: [ClaudeTranscript.Message]
    }

    public enum Error: LocalizedError {
        case missingTranscript
        case emptyTranscript
        case wrongSession
        case destinationExists

        public var errorDescription: String? {
            switch self {
            case .missingTranscript:
                String(
                    localized: """
                    Diese Claude-Session hat noch keinen Verlauf. \
                    Übernehmen ist nach dem ersten Turn möglich.
                    """,
                    bundle: .main,
                )
            case .emptyTranscript:
                String(localized: "Der Verlauf dieser Claude-Session ist leer.", bundle: .main)
            case .wrongSession:
                String(localized: "Der Claude-Verlauf gehört nicht zu dieser Session.", bundle: .main)
            case .destinationExists:
                String(localized: "Das Übergabearchiv für diese Claude-Session existiert bereits.", bundle: .main)
            }
        }
    }

    /// Copies only this session, its own subagents and its local project context. The source is never changed.
    public static func export(
        sessionID: UUID,
        workingDirectory: URL,
        configurationDirectory: URL?,
        destinationDirectory: URL,
    ) throws -> Result {
        let source = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        let data = try sourceData(source, sessionID: sessionID)
        var transcript = ClaudeTranscript.parse(data, revision: String(data.count))
        transcript
            .modifiedAt = (try? FileManager.default.attributesOfItem(atPath: source.path))?[.modificationDate] as? Date
        return try archive(
            data,
            source: source,
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            destinationDirectory: destinationDirectory,
            transcript: transcript,
        )
    }
}

extension ClaudeHandoffArchive {
    static func sourceData(_ source: URL, sessionID: UUID) throws -> Data {
        guard FileManager.default.fileExists(atPath: source.path) else { throw Error.missingTranscript }
        let data = try Data(contentsOf: source)
        guard !data.isEmpty else { throw Error.emptyTranscript }
        guard belongsToSession(data, sessionID: sessionID) else { throw Error.wrongSession }
        return data
    }

    static func archive(
        _ data: Data, source: URL, sessionID: UUID, workingDirectory: URL,
        destinationDirectory: URL, transcript: ClaudeTranscript,
    ) throws -> Result {
        let archive = destinationDirectory.appendingPathComponent(archiveName(sessionID), isDirectory: true)
        guard !FileManager.default.fileExists(atPath: archive.path) else { throw Error.destinationExists }
        let temporary = destinationDirectory.appendingPathComponent(
            ".\(archive.lastPathComponent).partial",
            isDirectory: true,
        )
        guard !FileManager.default.fileExists(atPath: temporary.path) else { throw Error.destinationExists }

        do {
            try createDestinationDirectoryIfNeeded(destinationDirectory)
            try createPrivateDirectory(temporary)
            var files: [ArchiveFile] = []
            try archiveSource(
                data,
                source: source,
                to: temporary.appendingPathComponent("transcript.jsonl"),
                files: &files,
            )
            let resources = try archiveRelatedFiles(
                for: source,
                data: data,
                sessionID: sessionID,
                into: temporary,
                files: &files,
            )
            try write(ClaudeHandoffConversation.render(data), to: temporary.appendingPathComponent("conversation.md"))
            let manifest = Manifest(
                sessionID: sessionID,
                workingDirectory: workingDirectory,
                source: source,
                files: files,
                resources: resources,
                transcript: transcript,
            )
            try writeMetadata(manifest, into: temporary)
            try FileManager.default.moveItem(at: temporary, to: archive)
            return result(archive, transcript: transcript)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    static func archiveRelatedFiles(
        for source: URL, data: Data, sessionID: UUID, into temporary: URL, files: inout [ArchiveFile],
    ) throws -> [AssociatedResource] {
        let sessionDirectory = source.deletingPathExtension()
        var resources: [AssociatedResource] = []
        for name in ["subagents", "tool-results", "tasks", "plans"] {
            try resources.append(copyAssociatedDirectory(
                sessionDirectory.appendingPathComponent(name),
                named: name,
                into: temporary,
                files: &files,
            ))
        }
        try resources.append(copyAssociatedDirectory(
            source.deletingLastPathComponent().appendingPathComponent("memory"),
            named: "project-memory",
            into: temporary,
            files: &files,
        ))
        let configuration = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try resources.append(copyAssociatedDirectory(
            configuration.appendingPathComponent("tasks/\(sessionID.uuidString.lowercased())"),
            named: "claude-tasks",
            into: temporary,
            files: &files,
        ))
        for plan in referencedPlanURLs(in: data, plansRoot: configuration.appendingPathComponent("plans")) {
            try resources.append(copyAssociatedFile(
                plan,
                named: "plans/\(plan.lastPathComponent)",
                into: temporary,
                files: &files,
            ))
        }
        return resources
    }

    static func writeMetadata(_ manifest: Manifest, into directory: URL) throws {
        try write(JSONEncoder.sorted.encode(manifest), to: directory.appendingPathComponent("manifest.json"))
        try write(instructions(for: manifest), to: directory.appendingPathComponent("CODEX_HANDOFF.md"))
    }

    static func result(_ archive: URL, transcript: ClaudeTranscript) -> Result {
        Result(
            archiveDirectory: archive,
            manifestURL: archive.appendingPathComponent("manifest.json"),
            instructionsURL: archive.appendingPathComponent("CODEX_HANDOFF.md"),
            conversationURL: archive.appendingPathComponent("conversation.md"),
            messageCount: transcript.messages.count,
            goalCondition: transcript.goalCondition,
            pendingQuestion: transcript.pendingQuestion,
            hasActiveGoal: transcript.hasActiveGoal,
            isGoalPaused: transcript.isGoalPaused,
            isUsageLimited: transcript.isUsageLimited,
            achievedGoal: transcript.achievedGoal,
            recentMessages: Array(transcript.messages.suffix(12)),
        )
    }

    struct ArchiveFile: Codable, Equatable {
        let archivedPath: String
        let sourcePath: String
        let byteCount: Int
        let sha256: String
    }

    struct AssociatedResource: Codable, Equatable {
        let sourcePath: String
        let archivePath: String?
        let status: String
    }

    struct Manifest: Codable {
        let format: String
        let sessionID: String
        let workingDirectory: String
        let sourceTranscript: String
        let exportedAt: Date
        let visibleConversationCount: Int
        let goalCondition: String?
        let pendingQuestion: String?
        let isActive: Bool
        let isPaused: Bool
        let hasActiveGoal: Bool
        let isUsageLimited: Bool
        let achievedGoal: String?
        let files: [ArchiveFile]
        let associatedResources: [AssociatedResource]

        init(
            sessionID: UUID,
            workingDirectory: URL,
            source: URL,
            files: [ArchiveFile],
            resources: [AssociatedResource],
            transcript: ClaudeTranscript,
        ) {
            format = "terminal-cockpit-claude-handoff-v1"
            self.sessionID = sessionID.uuidString.lowercased()
            self.workingDirectory = workingDirectory.path
            sourceTranscript = source.path
            exportedAt = Date()
            visibleConversationCount = transcript.messages.count
            goalCondition = transcript.goalCondition
            pendingQuestion = transcript.pendingQuestion
            isActive = transcript.isActive()
            isPaused = transcript.isGoalPaused
            hasActiveGoal = transcript.hasActiveGoal
            isUsageLimited = transcript.isUsageLimited
            achievedGoal = transcript.achievedGoal
            self.files = files.sorted { $0.archivedPath < $1.archivedPath }
            associatedResources = resources.sorted { $0.sourcePath < $1.sourcePath }
        }
    }
}
