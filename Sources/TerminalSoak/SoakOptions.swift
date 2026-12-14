import Foundation

struct SoakOptions {
    let duration: Duration
    let sessionCount: Int
    let rendererSwitchCount: Int
    let burstLineCount: Int
    let scrollbackWarmupLineCount: Int
    let replayStressBytes: Int
    let outputURL: URL

    static func parse(arguments: [String]) throws -> Self {
        var values = SoakOptionValues()
        var index = 1

        while index < arguments.count {
            let option = arguments[index]
            guard index + 1 < arguments.count else { throw SoakOptionError.missingValue(option) }
            try values.apply(option: option, value: arguments[index + 1])
            index += 2
        }
        return try values.options()
    }
}

private struct SoakOptionValues {
    var seconds = 1800
    var sessions = 12
    var rendererSwitches = 100
    var burstLines = 10000
    var scrollbackWarmupLines = 2500
    var replayBytes = 3 * 1024 * 1024
    var outputPath: String?

    mutating func apply(option: String, value: String) throws {
        switch option {
        case "--seconds":
            seconds = try positiveInteger(value, option: option)
        case "--sessions":
            sessions = try positiveInteger(value, option: option)
        case "--renderer-switches":
            guard let parsed = Int(value), parsed >= 0 else { throw SoakOptionError.invalidValue(option) }
            rendererSwitches = parsed
        case "--burst-lines":
            burstLines = try positiveInteger(value, option: option)
        case "--scrollback-warmup-lines":
            scrollbackWarmupLines = try positiveInteger(value, option: option)
        case "--replay-stress-bytes":
            replayBytes = try positiveInteger(value, option: option)
        case "--output":
            outputPath = value
        default:
            throw SoakOptionError.unknownOption(option)
        }
    }

    func options() throws -> SoakOptions {
        guard let outputPath else { throw SoakOptionError.missingValue("--output") }
        return SoakOptions(
            duration: .seconds(seconds),
            sessionCount: sessions,
            rendererSwitchCount: rendererSwitches,
            burstLineCount: burstLines,
            scrollbackWarmupLineCount: scrollbackWarmupLines,
            replayStressBytes: replayBytes,
            outputURL: URL(fileURLWithPath: outputPath),
        )
    }

    private func positiveInteger(_ value: String, option: String) throws -> Int {
        guard let parsed = Int(value), parsed > 0 else { throw SoakOptionError.invalidValue(option) }
        return parsed
    }
}

enum SoakOptionError: LocalizedError {
    case invalidValue(String)
    case missingValue(String)
    case unknownOption(String)

    var errorDescription: String? {
        switch self {
        case let .invalidValue(option): "Invalid value for \(option)."
        case let .missingValue(option): "Missing value for \(option)."
        case let .unknownOption(option): "Unknown option \(option)."
        }
    }
}
