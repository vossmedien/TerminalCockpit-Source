import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation
import InstructionFeature

@main
enum M54InstructionProbeMain {
    static func main() async {
        var client: CodexAppServerClient?
        do {
            let options = try ProbeOptions.parse()
            client = try await CodexAppServerClient.connect(
                executableURL: options.executable,
                profile: CodexRuntimeProfile(
                    homeDirectory: options.codexHome,
                    sqliteDirectory: options.codexHome,
                    logDirectory: options.codexHome.appending(path: "log", directoryHint: .isDirectory),
                    overridesSQLiteDirectory: false,
                ),
                clientInfo: AppServerClientInfo(
                    name: "terminal_cockpit_m54_probe",
                    title: "Terminal Cockpit M5.4 Probe",
                    version: "0.5.4",
                ),
            )
            guard let client else { throw ProbeError.connectionUnavailable }
            let result = try await client.startThread(cwd: options.project, timeout: .seconds(90))
            let snapshot = InstructionSnapshotBuilder().make(
                projectRoot: options.project,
                workingDirectory: options.project,
                globalRoot: options.codexHome,
                runtimePaths: result.instructionSources,
            )
            let report = ProbeReport(result: result, snapshot: snapshot)
            try write(report)
            try? await client.archiveThread(id: result.thread.id)
            await client.stop()
            guard report.passed else { Foundation.exit(EXIT_FAILURE) }
        } catch {
            await client?.stop()
            FileHandle.standardError.write(Data("M5.4 probe failed: \(error.localizedDescription)\n".utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func write(_ report: ProbeReport) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(encoder.encode(report) + Data("\n".utf8))
    }
}

private struct ProbeOptions {
    let executable: URL
    let codexHome: URL
    let project: URL

    static func parse() throws -> ProbeOptions {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let executable = value(after: "--codex", in: arguments),
              let codexHome = value(after: "--codex-home", in: arguments),
              let project = value(after: "--project", in: arguments)
        else { throw ProbeError.invalidArguments }
        return ProbeOptions(
            executable: URL(fileURLWithPath: executable),
            codexHome: URL(fileURLWithPath: codexHome, isDirectory: true),
            project: URL(fileURLWithPath: project, isDirectory: true),
        )
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}

private struct ProbeReport: Encodable {
    struct Source: Encodable {
        let displayPath: String
        let scope: String
        let state: String
    }

    let generatedAt = Date()
    let runtimeSourceCount: Int
    let runtimeVerified: Bool
    let loadedCount: Int
    let warning: Bool
    let sources: [Source]
    let passed: Bool

    init(result: ThreadOperationResult, snapshot: InstructionSnapshot) {
        runtimeSourceCount = result.instructionSources.count
        runtimeVerified = snapshot.isRuntimeVerified
        loadedCount = snapshot.loadedCount
        warning = snapshot.hasWarning
        sources = snapshot.sources.map {
            Source(displayPath: $0.displayPath, scope: $0.scope.rawValue, state: $0.state.rawValue)
        }
        passed = runtimeVerified
            && loadedCount > 0
            && sources.contains { $0.displayPath == "AGENTS.md" && $0.state == "loaded" }
    }
}

private enum ProbeError: LocalizedError {
    case connectionUnavailable
    case invalidArguments

    var errorDescription: String? {
        switch self {
        case .connectionUnavailable: "App-Server-Verbindung nicht verfügbar."
        case .invalidArguments: "Erwartet: --codex <Pfad> --codex-home <Pfad> --project <Pfad>."
        }
    }
}
