import Foundation

struct RuntimeProbeOptions {
    let workingDirectory: URL
    let outputURL: URL

    static func parse(_ arguments: [String]) throws -> Self {
        guard let cwdIndex = arguments.firstIndex(of: "--cwd"), arguments.indices.contains(cwdIndex + 1),
              let outputIndex = arguments.firstIndex(of: "--output"), arguments.indices.contains(outputIndex + 1)
        else { throw RuntimeProbeError.usage }
        return Self(
            workingDirectory: URL(filePath: arguments[cwdIndex + 1], directoryHint: .isDirectory),
            outputURL: URL(filePath: arguments[outputIndex + 1]),
        )
    }
}

enum RuntimeProbeError: Error, LocalizedError {
    case usage

    var errorDescription: String? {
        "Aufruf: CodexRuntimeProbe --cwd <Ordner> --output <JSON>"
    }
}
