import Darwin
import Foundation

@main
enum M41AccountIsolationProbeMain {
    static func main() async throws {
        let report = try await M41ProbeRunner().run()
        let data = try JSONEncoder.pretty.encode(report)
        FileHandle.standardOutput.write(data + Data("\n".utf8))
        guard report.passed else { exit(EXIT_FAILURE) }
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
