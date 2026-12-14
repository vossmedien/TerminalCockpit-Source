import Foundation
import TerminalAPI

public struct CodexLaunchRequest: Sendable {
    public let workingDirectory: URL
    public let arguments: [String]
    public let environmentOverrides: [String: String]
    public let scrollbackLines: Int

    public init(
        workingDirectory: URL,
        arguments: [String] = [],
        environmentOverrides: [String: String] = [:],
        scrollbackLines: Int = 10000,
    ) {
        self.workingDirectory = workingDirectory
        self.arguments = arguments
        self.environmentOverrides = environmentOverrides
        self.scrollbackLines = scrollbackLines
    }
}

public struct CodexLaunchPlan: Sendable {
    public let configuration: TerminalLaunchConfiguration

    public init(configuration: TerminalLaunchConfiguration) {
        self.configuration = configuration
    }
}
