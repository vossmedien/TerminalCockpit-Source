import Foundation
import PerformanceSupport

struct SoakReport: Codable {
    let startedAt: Date
    let finishedAt: Date
    let requestedSeconds: Double
    let actualSeconds: Double
    let sessionCount: Int
    let iterations: Int
    let inputOperations: Int
    let resizeOperations: Int
    let rendererSwitchOperations: Int
    let maximumActiveRenderers: Int
    let burstLineCount: Int
    let burstMilliseconds: Double
    let scrollbackWarmupLineCount: Int
    let replayStressBytesWritten: Int
    let replayStressMilliseconds: Double
    let replayBytesRetained: Int
    let replayByteCapacity: Int
    let latencyMillisecondsP50: Double
    let latencyMillisecondsP95: Double
    let latencyMillisecondsMax: Double
    let latencyOverTwoSecondsCount: Int
    let processSamples: [ProcessTreeSample]
    let appRSSKilobytesMax: Int
    let appRSSKilobytesGrowth: Int
    let appCPUPercentAverage: Double
    let childRSSKilobytesMax: Int
    let childCPUPercentAverage: Double
    let mainThreadDelayMillisecondsMax: Double
    let mainThreadDelaysOver100Milliseconds: Int
    let budgetViolations: [String]
    let errors: [String]

    var passed: Bool {
        errors.isEmpty && budgetViolations.isEmpty
    }

    func withBudgetViolations(_ violations: [String]) -> Self {
        Self(
            startedAt: startedAt,
            finishedAt: finishedAt,
            requestedSeconds: requestedSeconds,
            actualSeconds: actualSeconds,
            sessionCount: sessionCount,
            iterations: iterations,
            inputOperations: inputOperations,
            resizeOperations: resizeOperations,
            rendererSwitchOperations: rendererSwitchOperations,
            maximumActiveRenderers: maximumActiveRenderers,
            burstLineCount: burstLineCount,
            burstMilliseconds: burstMilliseconds,
            scrollbackWarmupLineCount: scrollbackWarmupLineCount,
            replayStressBytesWritten: replayStressBytesWritten,
            replayStressMilliseconds: replayStressMilliseconds,
            replayBytesRetained: replayBytesRetained,
            replayByteCapacity: replayByteCapacity,
            latencyMillisecondsP50: latencyMillisecondsP50,
            latencyMillisecondsP95: latencyMillisecondsP95,
            latencyMillisecondsMax: latencyMillisecondsMax,
            latencyOverTwoSecondsCount: latencyOverTwoSecondsCount,
            processSamples: processSamples,
            appRSSKilobytesMax: appRSSKilobytesMax,
            appRSSKilobytesGrowth: appRSSKilobytesGrowth,
            appCPUPercentAverage: appCPUPercentAverage,
            childRSSKilobytesMax: childRSSKilobytesMax,
            childCPUPercentAverage: childCPUPercentAverage,
            mainThreadDelayMillisecondsMax: mainThreadDelayMillisecondsMax,
            mainThreadDelaysOver100Milliseconds: mainThreadDelaysOver100Milliseconds,
            budgetViolations: violations,
            errors: errors,
        )
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try data.write(to: url, options: .atomic)
    }
}
