import DesignSystem
import Foundation
import SwiftUI

struct M62FixtureOptions {
    let supportPath: String
    let runsAppServerBurstFixture: Bool
    let reducesMotion: Bool
    let reducesTransparency: Bool
    let increasesContrast: Bool
    let colorScheme: ColorScheme?
    let uiScale: CockpitUIScale?
    let terminalFontSize: Double?
    let suspendsPrecisionTranscription: Bool

    static func current(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments,
    ) -> Self {
        let explicitSupportPath = argument(after: "--support-path", in: arguments)
            ?? environment["TERMINAL_COCKPIT_APP_SUPPORT_PATH"]
        let persistedSupportPath = UserDefaults.standard.string(forKey: supportPathDefaultsKey)
        let supportPath = explicitSupportPath
            ?? persistedSupportPath
            ?? "/tmp/terminal-cockpit-m62-fixture"
        if explicitSupportPath != nil {
            UserDefaults.standard.set(supportPath, forKey: supportPathDefaultsKey)
        }
        return Self(
            supportPath: supportPath,
            runsAppServerBurstFixture: arguments.contains("--app-server-burst"),
            reducesMotion: arguments.contains("--reduce-motion")
                || environment["M63_REDUCE_MOTION"] == "1",
            reducesTransparency: arguments.contains("--reduce-transparency"),
            increasesContrast: arguments.contains("--increase-contrast"),
            colorScheme: selectedColorScheme(arguments),
            uiScale: selectedUIScale(arguments),
            terminalFontSize: argument(after: "--terminal-font-size", in: arguments).flatMap(Double.init),
            suspendsPrecisionTranscription: arguments.contains("--suspend-precision-transcription"),
        )
    }

    private static func selectedColorScheme(_ arguments: [String]) -> ColorScheme? {
        if arguments.contains("--dark") {
            return .dark
        }
        if arguments.contains("--light") {
            return .light
        }
        return nil
    }

    private static func selectedUIScale(_ arguments: [String]) -> CockpitUIScale? {
        argument(after: "--ui-scale", in: arguments).flatMap(CockpitUIScale.init(rawValue:))
    }

    private static func argument(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag) else { return nil }
        let valueIndex = arguments.index(after: index)
        guard arguments.indices.contains(valueIndex) else { return nil }
        return arguments[valueIndex]
    }

    private static let supportPathDefaultsKey = "M73FixtureSupportPath"
}
