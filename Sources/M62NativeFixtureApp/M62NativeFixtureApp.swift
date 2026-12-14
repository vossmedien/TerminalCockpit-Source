import AccountFeature
import AppShell
import CoreDomain
import DesignSystem
import Diagnostics
import SessionFeature
import SQLitePersistenceAdapter
import SwiftUI
import TerminalAPI
import VoiceInputFeature
import VoiceInputSpeechAdapter

@main
struct M62NativeFixtureApp: App {
    private let persistence: SQLiteAppPersistence?
    private let diagnostics: DiagnosticStore?
    private let options: M62FixtureOptions
    private let windowRegistry: CockpitWindowRegistry
    private let accountManager: any AccountRuntimeManaging
    private let sessionCatalog: SessionCatalog
    private let sessionCommands: SessionCommandCoordinator
    private let voiceInputService: (any VoiceInputService)?

    init() {
        let options = M62FixtureOptions.current()
        let fixtureRuntime = M73FixtureRuntime.make(supportPath: options.supportPath)
        self.options = options
        persistence = try? SQLiteAppPersistence(
            databaseURL: URL(filePath: options.supportPath).appending(path: "cockpit.sqlite"),
        )
        diagnostics = try? DiagnosticStore(
            directory: URL(filePath: options.supportPath).appending(path: "Diagnostics"),
        )
        windowRegistry = CockpitWindowRegistry()
        accountManager = fixtureRuntime.accountManager
        sessionCatalog = fixtureRuntime.sessionCatalog
        sessionCommands = fixtureRuntime.sessionCommands
        if options.suspendsPrecisionTranscription {
            UserDefaults.standard.set(true, forKey: "cockpit.voice.precise-local")
        }
        #if DEBUG
            voiceInputService = options.suspendsPrecisionTranscription
                ? AppleVoiceInputService.debugSuspendedPrecisionFixture()
                : nil
        #else
            voiceInputService = nil
        #endif
    }

    var body: some Scene {
        WindowGroup("Terminal Cockpit") {
            FixtureRoot(
                persistence: persistence,
                diagnostics: diagnostics,
                options: options,
                windowRegistry: windowRegistry,
                accountManager: accountManager,
                sessionCatalog: sessionCatalog,
                sessionCommands: sessionCommands,
                voiceInputService: voiceInputService,
            )
        }
        .defaultSize(width: 1120, height: 720)
        .windowToolbarStyle(.unified)
        .commands { CockpitCommands() }
    }
}

private struct FixtureRoot: View {
    let persistence: SQLiteAppPersistence?
    let diagnostics: DiagnosticStore?
    let options: M62FixtureOptions
    let windowRegistry: CockpitWindowRegistry
    let accountManager: any AccountRuntimeManaging
    let sessionCatalog: SessionCatalog
    let sessionCommands: SessionCommandCoordinator
    let voiceInputService: (any VoiceInputService)?

    var body: some View {
        if options.runsAppServerBurstFixture {
            M82AppServerBurstFixtureView()
                .preferredColorScheme(options.colorScheme)
        } else {
            CockpitRootView(
                persistence: persistence,
                diagnostics: diagnostics,
                terminalSessionFactory: TerminalSessionFactory { FixtureTerminalSession() },
                sessionCatalog: sessionCatalog,
                sessionCommands: sessionCommands,
                accountManager: accountManager,
                windowRegistry: windowRegistry,
                voiceInputService: voiceInputService,
                reduceMotionOverride: options.reducesMotion ? true : nil,
                uiScaleOverride: options.uiScale,
                terminalFontSizeOverride: options.terminalFontSize,
            )
            .environment(
                \.cockpitVisualOverrides,
                CockpitVisualOverrides(
                    reduceTransparency: options.reducesTransparency ? true : nil,
                    increasedContrast: options.increasesContrast ? true : nil,
                ),
            )
            .preferredColorScheme(options.colorScheme)
        }
    }
}
