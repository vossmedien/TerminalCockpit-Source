import Darwin
import Foundation

@main
enum M43HandoffProbeMain {
    static func main() async throws {
        let options = try M43ProbeOptions.parse(Array(CommandLine.arguments.dropFirst()))
        let report = try await M43ProbeRunner().run(options)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(encoder.encode(report) + Data("\n".utf8))
        guard report.passed else { exit(EXIT_FAILURE) }
    }
}
