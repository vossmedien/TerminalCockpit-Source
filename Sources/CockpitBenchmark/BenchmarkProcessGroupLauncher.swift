import Darwin
import Foundation
import TerminalAPI

enum BenchmarkProcessGroupLauncher {
    static let mode = "--m04-process-group-wrapper"
    static var executableURL: URL {
        currentExecutableURL()
    }

    static func wrap(
        _ configuration: TerminalLaunchConfiguration,
        launcherURL: URL = executableURL,
    ) -> TerminalLaunchConfiguration {
        TerminalLaunchConfiguration(
            executable: launcherURL,
            arguments: [mode, configuration.executable.path] + configuration.arguments,
            workingDirectory: configuration.workingDirectory,
            environment: configuration.environment,
            inheritsEnvironment: configuration.inheritsEnvironment,
            scrollbackLines: configuration.scrollbackLines,
        )
    }

    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        guard arguments.dropFirst().first == mode else { return false }
        guard arguments.count >= 3 else { exit(EXIT_FAILURE) }

        let target = arguments[2]
        guard target.hasPrefix("/"), !target.contains("\0") else { exit(EXIT_FAILURE) }
        let processIdentifier = getpid()
        guard getpgrp() == processIdentifier || setpgid(0, 0) == 0,
              getpgrp() == processIdentifier
        else { exit(EXIT_FAILURE) }

        var executableArguments: [UnsafeMutablePointer<CChar>?] = []
        for argument in [target] + arguments.dropFirst(3) {
            guard let duplicate = strdup(argument) else { exit(EXIT_FAILURE) }
            executableArguments.append(duplicate)
        }
        executableArguments.append(nil)
        defer {
            for pointer in executableArguments {
                if let pointer {
                    free(pointer)
                }
            }
        }
        _ = executableArguments.withUnsafeMutableBufferPointer { arguments in
            execv(target, arguments.baseAddress)
        }
        exit(EXIT_FAILURE)
    }

    private static func currentExecutableURL() -> URL {
        let workingDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return URL(fileURLWithPath: CommandLine.arguments[0], relativeTo: workingDirectory).standardizedFileURL
    }
}
