import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import CoreDomain
import Foundation

@main
enum M51ModelProbeMain {
    static func main() async throws {
        let executable = try CodexExecutableLocator().locate(
            environment: ProcessInfo.processInfo.environment,
        ).url
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
        let source = AppServerSessionSource(
            account: CodexAccountDescriptor(id: AccountID(), name: "Probe"),
            executableURL: executable,
            profile: CodexRuntimeProfile(
                homeDirectory: home,
                sqliteDirectory: home,
                logDirectory: home.appending(path: "log", directoryHint: .isDirectory),
                overridesSQLiteDirectory: false,
            ),
        )
        do {
            let models = try await source.readModels(includeHidden: true)
            let report = M51ModelProbeReport(models: models)
            try write(report)
            await source.stop()
            guard report.passed else { Foundation.exit(1) }
        } catch {
            await source.stop()
            throw error
        }
    }

    private static func write(_ report: M51ModelProbeReport) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(encoder.encode(report) + Data("\n".utf8))
    }
}

private struct M51ModelProbeReport: Encodable {
    let generatedAt: Date
    let modelCount: Int
    let visibleModelCount: Int
    let defaultModelCount: Int
    let availabilityHintCount: Int
    let upgradeHintCount: Int
    let allVisibleModelsHaveReasoning: Bool
    let reasoningSequences: [[String]]
    let passed: Bool

    init(models: [CodexModelOption]) {
        generatedAt = Date()
        let visible = models.filter { !$0.hidden }
        modelCount = models.count
        visibleModelCount = visible.count
        defaultModelCount = visible.count(where: \.isDefault)
        availabilityHintCount = visible.count { $0.availabilityMessage != nil }
        upgradeHintCount = visible.count { $0.upgrade != nil }
        allVisibleModelsHaveReasoning = visible.allSatisfy { !$0.reasoningOptions.isEmpty }
        reasoningSequences = visible.map { $0.reasoningOptions.map(\.effort) }
        passed = !visible.isEmpty
            && defaultModelCount == 1
            && allVisibleModelsHaveReasoning
    }
}
