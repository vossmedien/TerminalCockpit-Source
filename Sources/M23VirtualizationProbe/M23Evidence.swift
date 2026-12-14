import Foundation

struct M23Evidence: Codable {
    let generatedAt: Date
    let sessionCount: Int
    let readySessionCount: Int
    let uniqueProcessCount: Int
    let requestedVisibleRendererCount: Int
    let activeRenderersBeforeFocus: Int
    let activeRenderersAfterFocus: Int
    let focusedProcessUnchanged: Bool
    let inputLatencyP95Milliseconds: Double
    let appRSSKilobytesMax: Int
    let appCPUPercentAverage: Double
    let mainThreadDelayMillisecondsMax: Double
    let mainThreadDelaysOver100Milliseconds: Int
    let errors: [String]

    var passed: Bool {
        errors.isEmpty && readySessionCount == sessionCount && uniqueProcessCount == sessionCount &&
            activeRenderersBeforeFocus == 0 &&
            activeRenderersAfterFocus == requestedVisibleRendererCount && focusedProcessUnchanged &&
            inputLatencyP95Milliseconds <= 32 && appRSSKilobytesMax <= 250 * 1024 &&
            appCPUPercentAverage <= 2 && mainThreadDelaysOver100Milliseconds == 0
    }
}

struct M23Options {
    let outputURL: URL
    let visibleRendererCount: Int

    static func parse(arguments: [String] = CommandLine.arguments) throws -> Self {
        let fallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appending(path: "docs/evidence/M2.3/virtualization-probe.json")
        var outputURL = fallback
        var visibleRendererCount = 1
        var index = 1
        while index < arguments.count {
            guard index + 1 < arguments.count else { throw M23ProbeError.invalidArguments }
            switch arguments[index] {
            case "--output":
                outputURL = URL(fileURLWithPath: arguments[index + 1])
            case "--visible-renderers":
                guard let count = Int(arguments[index + 1]), (1 ... 12).contains(count) else {
                    throw M23ProbeError.invalidArguments
                }
                visibleRendererCount = count
            default:
                throw M23ProbeError.invalidArguments
            }
            index += 2
        }
        return Self(outputURL: outputURL, visibleRendererCount: visibleRendererCount)
    }
}

enum M23ProbeError: LocalizedError {
    case invalidArguments
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments:
            "Erwartet: M23VirtualizationProbe [--output DATEI] [--visible-renderers 1...12]"
        case let .timeout(marker): "Timeout beim Warten auf \(marker)."
        }
    }
}
