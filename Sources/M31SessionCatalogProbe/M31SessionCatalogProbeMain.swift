import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import CoreDomain
import Foundation
import SessionFeature

@main
enum M31SessionCatalogProbeMain {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("M3.1 probe FAIL: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }
}

private extension M31SessionCatalogProbeMain {
    static func run() async throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let usesMainProfile = ProcessInfo.processInfo.environment["M31_MAIN_PROFILE"] == "1"
        let executable = try CodexExecutableLocator().locate(
            environment: ProcessInfo.processInfo.environment,
        ).url
        let sources = usesMainProfile
            ? [makeMainSource(executable: executable)]
            : makeSources(
                root: cwd.appending(path: "work/M0.3/profiles", directoryHint: .isDirectory),
                executable: executable,
            )
        let started = DispatchTime.now().uptimeNanoseconds
        let snapshot = await SessionCatalog(sources: sources).sessions(forProjectAt: cwd, forceRefresh: true)
        report(snapshot.failures)
        let scale = await measureScale(cwd: cwd)
        for source in sources {
            await source.stop()
        }
        let evidence = evidence(
            snapshot: snapshot,
            accountCount: sources.count,
            refreshMilliseconds: milliseconds(since: started),
            scale: scale,
        )
        let outputName = usesMainProfile ? "main-profile-probe.json" : "session-catalog-probe.json"
        try write(evidence, to: cwd.appending(path: "docs/evidence/M3.1/\(outputName)"))
        guard evidence.passed else { throw ProbeError.acceptanceFailed }
        print("M3.1 probe PASS: \(snapshot.sessions.count) real, 100-ref P95 \(scale.p95) ms")
    }

    static func makeSources(root: URL, executable: URL) -> [AppServerSessionSource] {
        let specifications = [
            ("profile-a-cli", "Profil A", "31000000-0000-0000-0000-000000000001"),
            ("profile-b-cli", "Profil B", "31000000-0000-0000-0000-000000000002"),
        ]
        return specifications.map { folder, name, identifier in
            let base = root.appending(path: folder, directoryHint: .isDirectory)
            let home = base.appending(path: "home", directoryHint: .isDirectory)
            let profile = CodexRuntimeProfile(
                homeDirectory: home,
                sqliteDirectory: home,
                logDirectory: base.appending(path: "logs", directoryHint: .isDirectory),
            )
            let account = CodexAccountDescriptor(
                id: AccountID(rawValue: UUID(uuidString: identifier) ?? UUID()),
                name: name,
            )
            return AppServerSessionSource(account: account, executableURL: executable, profile: profile)
        }
    }

    static func makeMainSource(executable: URL) -> AppServerSessionSource {
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
        let logDirectory = ProcessInfo.processInfo.environment["M31_APP_LOGS"] == "1"
            ? FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Terminal Cockpit/AppServerLogs")
            : home.appending(path: "log", directoryHint: .isDirectory)
        let profile = CodexRuntimeProfile(
            homeDirectory: home,
            sqliteDirectory: home,
            logDirectory: logDirectory,
            overridesSQLiteDirectory: false,
        )
        let account = CodexAccountDescriptor(
            id: AccountID(rawValue: UUID(uuidString: "31000000-0000-0000-0000-000000000000") ?? UUID()),
            name: "Main",
        )
        return AppServerSessionSource(account: account, executableURL: executable, profile: profile)
    }

    static func measureScale(cwd: URL) async -> (count: Int, p95: Double) {
        let catalog = SessionCatalog(sources: [ScaleSessionSource(workingDirectory: cwd.path)])
        let initial = await catalog.sessions(forProjectAt: cwd, forceRefresh: true)
        var samples: [Double] = []
        for _ in 0 ..< 30 {
            let started = DispatchTime.now().uptimeNanoseconds
            _ = await catalog.sessions(forProjectAt: cwd)
            samples.append(milliseconds(since: started))
        }
        samples.sort()
        let index = max(0, Int((Double(samples.count) * 0.95).rounded(.up)) - 1)
        return (initial.sessions.count, samples[index])
    }

    static func report(_ failures: [SessionCatalogFailure]) {
        for failure in failures {
            FileHandle.standardError.write(Data(
                "M3.1 source \(failure.account.name): \(failure.message)\n".utf8,
            ))
        }
    }

    static func evidence(
        snapshot: ProjectSessionCatalogSnapshot,
        accountCount: Int,
        refreshMilliseconds: Double,
        scale: (count: Int, p95: Double),
    ) -> M31ProbeEvidence {
        let represented = Set(snapshot.sessions.map(\.account.id)).count
        return M31ProbeEvidence(
            generatedAt: Date(),
            configuredAccountCount: accountCount,
            representedAccountCount: represented,
            sourceReferenceCount: snapshot.sourceReferenceCount,
            matchingSessionCount: snapshot.sessions.count,
            archivedSessionCount: snapshot.sessions.count(where: \.archived),
            unavailableSessionCount: snapshot.sessions.count { $0.reachability != .available },
            realRefreshMilliseconds: refreshMilliseconds,
            scaleReferenceCount: scale.count,
            warmLookupP95Milliseconds: scale.p95,
            sourceFailures: snapshot.failures.count,
            passed: represented == accountCount
                && snapshot.failures.isEmpty
                && scale.count == 100
                && scale.p95 < 100,
        )
    }

    static func milliseconds(since started: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
    }

    static func write(_ evidence: M31ProbeEvidence, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(evidence).write(to: url, options: .atomic)
    }
}

private enum ProbeError: LocalizedError {
    case acceptanceFailed

    var errorDescription: String? {
        "Mindestens ein Abnahmekriterium wurde nicht erfüllt."
    }
}
