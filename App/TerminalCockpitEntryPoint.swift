import AppShell
import CodexRuntime
import Darwin
import Foundation

@main
@MainActor
enum TerminalCockpitEntryPoint {
    static func main() {
        let arguments = CommandLine.arguments
        guard CockpitBoardAcceptance.permitsLaunch else {
            FileHandle.standardError.write(Data("Board acceptance requires an isolated lab bundle.\n".utf8))
            exit(64)
        }
        guard let provider = credentialProvider(arguments.dropFirst().first) else {
            // A tile may restart the Cockpit from inside its session; its home and markers go before
            // anything starts.
            LaunchEnvironment.run()
            CockpitEnvironmentScrub.run()
            CockpitPerformanceProbes.start()
            TerminalCockpitApp.main()
            return
        }
        guard arguments.count == 3, let profileID = UUID(uuidString: arguments[2]) else {
            exit(64)
        }
        do {
            // No SwiftUI/runtime initialization, environment export, prompt or log on this path.
            let home = try CodexProviderCredential.commandHomeDirectory()
            guard setenv("HOME", home, 1) == 0 else {
                throw CodexProviderSetupError.credentialUnavailable
            }
            let credential = try provider.read(profileID)
            try FileHandle.standardOutput.write(contentsOf: credential)
        } catch {
            FileHandle.standardError.write(Data("Provider credential unavailable.\n".utf8))
            exit(1)
        }
    }

    private static func credentialProvider(_ argument: String?) -> CredentialProvider? {
        switch argument {
        case "--provider-credential": .deepSeek
        case "--xai-credential": .xAI
        default: nil
        }
    }

    private enum CredentialProvider {
        case deepSeek
        case xAI

        func read(_ profileID: UUID) throws -> Data {
            switch self {
            case .deepSeek: try CodexProviderCredential.read(profileID: profileID)
            case .xAI: try CodexProviderCredential.readXAI(profileID: profileID)
            }
        }
    }
}
