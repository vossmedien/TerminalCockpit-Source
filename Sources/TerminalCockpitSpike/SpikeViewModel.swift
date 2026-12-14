import AppKit
import CodexRuntime
import Combine
import Darwin
import Foundation
import TerminalAPI
import TerminalSwiftTermAdapter

@MainActor
final class SpikeViewModel: ObservableObject, TerminalSessionDelegate {
    typealias RuntimeInspection = @Sendable (URL, [String: String]) async throws -> CodexRuntimeMetadata

    @Published private(set) var workingDirectory: URL
    @Published private(set) var status = "Bereit"
    @Published private(set) var isRunning = false
    @Published private(set) var processIdentifier: Int32?
    @Published private(set) var isPreparing = false

    let session: any TerminalSession
    @Published private(set) var codexExecutable: URL?
    private let runtimeProfile: CodexRuntimeProfile
    private let inspectRuntime: RuntimeInspection
    private let e2eLaunchMode: SpikeE2ELaunchMode
    private var e2eCoordinator: SpikeE2ECoordinator?
    private var didStartE2E = false
    private var launchTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?

    static func live(environment: [String: String] = ProcessInfo.processInfo.environment) -> SpikeViewModel {
        let launchMode = SpikeE2EEnvironment.parse(environment)
        if case let .enabled(configuration) = launchMode {
            return SpikeViewModel(
                codexExecutable: configuration.codexExecutable,
                workingDirectory: configuration.workingDirectory,
                runtimeProfile: configuration.runtimeProfile,
                e2eLaunchMode: launchMode,
            )
        }
        let model = SpikeViewModel(codexExecutable: nil, e2eLaunchMode: launchMode)
        if case .disabled = launchMode {
            model.discoverCodexExecutable(environment: environment)
        }
        return model
    }

    init(
        session: any TerminalSession = SwiftTermSession(),
        codexExecutable: URL? = nil,
        workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        runtimeProfile: CodexRuntimeProfile = .spikeDefault(),
        e2eLaunchMode: SpikeE2ELaunchMode = .disabled,
        inspectRuntime: @escaping RuntimeInspection = { executable, environment in
            try await CodexRuntimeInspector().inspect(executableURL: executable, environment: environment)
        },
    ) {
        self.session = session
        self.codexExecutable = codexExecutable
        self.workingDirectory = workingDirectory
        self.runtimeProfile = runtimeProfile
        self.e2eLaunchMode = e2eLaunchMode
        self.inspectRuntime = inspectRuntime
        session.delegate = self
    }

    var canStart: Bool {
        codexExecutable != nil && !isRunning && !isPreparing
    }

    var canChooseWorkingDirectory: Bool {
        !isRunning && !isPreparing
    }

    func chooseWorkingDirectory() {
        guard canChooseWorkingDirectory else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Ordner wählen"
        guard panel.runModal() == .OK, let selectedURL = panel.url else { return }
        updateWorkingDirectory(selectedURL)
    }

    func updateWorkingDirectory(_ selectedURL: URL) {
        guard canChooseWorkingDirectory else { return }
        workingDirectory = selectedURL
    }

    func startCodex() {
        guard let codexExecutable else {
            status = "Codex CLI nicht im PATH gefunden"
            return
        }

        guard launchTask == nil else { return }
        isPreparing = true
        status = "Codex wird sicher geprüft"
        let launchWorkingDirectory = workingDirectory
        launchTask = Task { @MainActor [weak self] in
            await self?.launchTrustedCodex(codexExecutable, workingDirectory: launchWorkingDirectory)
        }
    }

    func terminate() {
        launchTask?.cancel()
        session.terminate()
    }

    func discoverCodexExecutable(environment: [String: String]) {
        guard discoveryTask == nil, codexExecutable == nil else { return }
        status = "Codex CLI wird gesucht"
        discoveryTask = Task { @MainActor [weak self] in
            let executable = await Task.detached(priority: .utility) {
                try? CodexRuntime.CodexExecutableLocator()
                    .locate(environment: environment)
                    .url
            }.value
            guard let self else { return }
            codexExecutable = executable
            status = executable == nil ? "Codex CLI nicht im PATH gefunden" : "Bereit"
            discoveryTask = nil
        }
    }

    func waitForDiscoveryCompletion() async {
        await discoveryTask?.value
    }

    func waitForLaunchCompletion() async {
        await launchTask?.value
    }

    func runOptInE2E() async {
        guard !didStartE2E else { return }
        didStartE2E = true
        switch e2eLaunchMode {
        case .disabled:
            return
        case let .enabled(configuration):
            status = "Automatisierter E2E läuft"
            let coordinator = SpikeE2ECoordinator(configuration: configuration, session: session)
            e2eCoordinator = coordinator
            await coordinator.run()
        case .invalid:
            status = "Ungültige E2E-Konfiguration"
            Darwin.exit(EXIT_FAILURE)
        }
    }

    func terminalSession(_: any TerminalSession, didReceive event: TerminalEvent) {
        e2eCoordinator?.receive(event)
        switch event {
        case let .started(processIdentifier):
            self.processIdentifier = processIdentifier
            isRunning = true
            status = "Codex läuft · PID \(processIdentifier)"
        case .outputChanged:
            break
        case let .resized(columns, rows):
            status = "Codex läuft · \(columns) × \(rows)"
        case let .titleChanged(title):
            status = title.isEmpty ? "Codex läuft" : title
        case .workingDirectoryChanged:
            break
        case let .terminated(exitCode):
            isRunning = false
            processIdentifier = nil
            status = exitCode.map { "Beendet · Exit \($0)" } ?? "Beendet"
        }
    }

    private func launchTrustedCodex(
        _ executable: URL,
        workingDirectory launchWorkingDirectory: URL,
    ) async {
        defer {
            isPreparing = false
            launchTask = nil
        }
        do {
            let profile = runtimeProfile
            try await Task.detached(priority: .utility) {
                try profile.prepare()
            }.value
            let metadata = try await inspectRuntime(executable, profile.environment)
            guard let executableIdentity = metadata.executableIdentity else {
                throw CodexExecutableIdentityError.unavailable
            }
            try Task.checkCancellation()
            let preparedConfiguration = try await PreparedTerminalLaunchConfiguration.prepare(
                TerminalLaunchConfiguration(
                    executable: executable,
                    arguments: profile.arguments,
                    workingDirectory: launchWorkingDirectory,
                    environment: profile.environment,
                ),
            )
            try Task.checkCancellation()
            try await Task.detached(priority: .userInitiated) {
                try executableIdentity.validate(executable)
            }.value
            try Task.checkCancellation()
            try session.start(preparedConfiguration: preparedConfiguration)
            session.focus()
        } catch is CancellationError {
            status = "Codex-Start abgebrochen"
        } catch {
            status = error.localizedDescription
        }
    }
}
