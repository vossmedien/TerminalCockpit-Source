import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation

extension M32SessionCommandsProbeMain {
    struct TurnChecks {
        let accepted: Bool
        let interrupted: Bool
        let materialized: Bool
    }

    struct CommandResult {
        let originalID: String
        let forkID: String
        let originalRenamed: Bool
        let resumed: Bool
        let turnAccepted: Bool
        let turnInterrupted: Bool
        let postInterruptTurnCompleted: Bool
        let forkRenamed: Bool
    }

    static func makeProfile(workspace: URL) -> CodexRuntimeProfile {
        let base = workspace.appending(path: "work/M0.3/profiles/profile-b-cli", directoryHint: .isDirectory)
        let home = base.appending(path: "home", directoryHint: .isDirectory)
        return CodexRuntimeProfile(
            homeDirectory: home,
            sqliteDirectory: home,
            logDirectory: base.appending(path: "logs", directoryHint: .isDirectory),
        )
    }

    static func allThreads(
        client: CodexAppServerClient,
        archived: Bool,
    ) async throws -> [ThreadRecord] {
        var records: [ThreadRecord] = []
        var cursor: String?
        repeat {
            let page = try await client.listThreads(.init(
                cursor: cursor,
                limit: 100,
                sourceKinds: ThreadListParams.allSourceKinds,
                archived: archived,
                useStateDbOnly: !archived,
            ))
            records += page.data
            cursor = page.nextCursor
        } while cursor != nil
        return records
    }

    static func cleanup(client: CodexAppServerClient, identifiers: [String]) async {
        for identifier in identifiers {
            try? await client.archiveThread(id: identifier, timeout: .seconds(30))
        }
    }

    static func milliseconds(since started: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
    }

    static func write(_ evidence: M32ProbeEvidence, workspace: URL) throws {
        let url = workspace.appending(path: "docs/evidence/M3.2/session-commands-probe.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(evidence).write(to: url, options: .atomic)
    }
}

enum ProbeError: LocalizedError {
    case acceptanceFailed

    var errorDescription: String? {
        "Mindestens ein M3.2-Abnahmekriterium wurde nicht erfüllt."
    }
}
