import CodexRuntime
import Foundation

@main
enum CodexAppServerProbeMain {
    static func main() async {
        let result = await CodexAppServerProbeCommand.execute()
        if let standardOutput = result.standardOutput {
            FileHandle.standardOutput.write(Data(standardOutput.utf8))
        }
        if let standardError = result.standardError {
            FileHandle.standardError.write(Data(standardError.utf8))
        }
        if result.exitStatus != EXIT_SUCCESS {
            Foundation.exit(result.exitStatus)
        }
    }
}

struct AppServerProbeCommandResult: Equatable, Sendable {
    let exitStatus: Int32
    let standardOutput: String?
    let standardError: String?
}

enum CodexAppServerProbeCommand {
    typealias Runner = @Sendable (ProbeOptions) async throws -> AppServerProbeReport

    static func execute(
        arguments: [String] = CommandLine.arguments,
        runner: @escaping Runner = { options in
            try await AppServerProbeRunner.run(options: options)
        },
    ) async -> AppServerProbeCommandResult {
        let options: ProbeOptions
        do {
            options = try ProbeOptions.parse(arguments: arguments)
        } catch let error as ProbeOptionsError {
            return failedResult(reason: error.rawValue)
        } catch {
            return failedResult(reason: "invalid_arguments")
        }

        let destination: CodexPrivateReportDestination
        do {
            destination = try CodexPrivateReportDestination(url: options.outputURL)
        } catch {
            return failedResult(reason: "report_destination_invalid")
        }

        let report: AppServerProbeReport
        do {
            report = try await runner(options).evaluated(expectedCLIVersion: options.expectedCLIVersion)
        } catch {
            report = .failedBeforeEvidence(expectedCLIVersion: options.expectedCLIVersion)
        }

        do {
            try destination.writeJSON(report)
        } catch {
            return failedResult(reason: "report_write_failed")
        }

        guard report.passed else {
            return failedResult(reason: report.failureReasons.map(\.rawValue).joined(separator: ","))
        }
        return AppServerProbeCommandResult(
            exitStatus: EXIT_SUCCESS,
            standardOutput: "M0.3 app-server probe passed: \(options.outputURL.path)\n",
            standardError: nil,
        )
    }
}

private extension CodexAppServerProbeCommand {
    static func failedResult(reason: String) -> AppServerProbeCommandResult {
        AppServerProbeCommandResult(
            exitStatus: EXIT_FAILURE,
            standardOutput: nil,
            standardError: "M0.3 probe failed: \(reason)\n",
        )
    }
}
