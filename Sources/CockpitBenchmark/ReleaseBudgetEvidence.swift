import Foundation

struct ReleaseBudgetEvidence: Codable, Equatable, Sendable {
    let inputP95Under32Milliseconds: Bool
    let appIdleCPUUnder2Percent: Bool
    let appRSSUnder250Megabytes: Bool
    let normalizedTotalTreeRSSLimitKilobytesPerSession: Int
    let normalizedTotalTreeIdleCPULimitPercentPerSession: Double
    let normalizedTotalTreeRSSWithinBudget: Bool
    let normalizedTotalTreeIdleCPUWithinBudget: Bool
    let readyP95Under10Seconds: Bool
    let noMainThreadDelayOver100Milliseconds: Bool
    let failingSessionCounts: [Int]

    var allMeasuredBudgetsMet: Bool {
        inputP95Under32Milliseconds && appIdleCPUUnder2Percent
            && appRSSUnder250Megabytes && normalizedTotalTreeRSSWithinBudget
            && normalizedTotalTreeIdleCPUWithinBudget && readyP95Under10Seconds
            && noMainThreadDelayOver100Milliseconds
    }

    static func evaluate(scales: [ScaleEvidence], burst: BurstEvidence) -> Self {
        let failing = scales.filter { scaleFailsBudget($0) }.map(\.sessionCount)
        let noHangs = scales.allSatisfy {
            within($0.mainThreadDelayMillisecondsMax, maximum: 100)
                && $0.mainThreadDelaysOver100Milliseconds == 0
        }
            && within(burst.mainThreadDelayMillisecondsMax, maximum: 100)
            && burst.mainThreadDelaysOver100Milliseconds == 0
        return Self(
            inputP95Under32Milliseconds: scales.allSatisfy { within($0.inputMillisecondsP95, maximum: 32) },
            appIdleCPUUnder2Percent: scales.allSatisfy { within($0.appCPUPercentAverage, maximum: 2) },
            appRSSUnder250Megabytes: scales.allSatisfy {
                $0.appRSSKilobytesMax >= 0 && $0.appRSSKilobytesMax <= 250 * 1024
            },
            normalizedTotalTreeRSSLimitKilobytesPerSession:
            ProcessTreeReleaseBudgets.maximumRSSKilobytesPerSession,
            normalizedTotalTreeIdleCPULimitPercentPerSession:
            ProcessTreeReleaseBudgets.maximumIdleCPUPercentPerSession,
            normalizedTotalTreeRSSWithinBudget: scales.allSatisfy {
                within(
                    $0.normalizedTotalRSSKilobytesPerSessionMax,
                    maximum: Double(ProcessTreeReleaseBudgets.maximumRSSKilobytesPerSession),
                )
            },
            normalizedTotalTreeIdleCPUWithinBudget: scales.allSatisfy {
                within(
                    $0.normalizedTotalCPUPercentPerSessionAverage,
                    maximum: ProcessTreeReleaseBudgets.maximumIdleCPUPercentPerSession,
                )
            },
            readyP95Under10Seconds: scales.allSatisfy { within($0.readyMillisecondsP95, maximum: 10000) },
            noMainThreadDelayOver100Milliseconds: noHangs,
            failingSessionCounts: failing,
        )
    }

    private static func scaleFailsBudget(_ scale: ScaleEvidence) -> Bool {
        !within(scale.inputMillisecondsP95, maximum: 32)
            || !within(scale.appCPUPercentAverage, maximum: 2)
            || scale.appRSSKilobytesMax < 0 || scale.appRSSKilobytesMax > 250 * 1024
            || !within(
                scale.normalizedTotalRSSKilobytesPerSessionMax,
                maximum: Double(ProcessTreeReleaseBudgets.maximumRSSKilobytesPerSession),
            )
            || !within(
                scale.normalizedTotalCPUPercentPerSessionAverage,
                maximum: ProcessTreeReleaseBudgets.maximumIdleCPUPercentPerSession,
            )
            || !within(scale.readyMillisecondsP95, maximum: 10000)
            || !within(scale.mainThreadDelayMillisecondsMax, maximum: 100)
            || scale.mainThreadDelaysOver100Milliseconds != 0
    }

    private static func within(_ value: Double, maximum: Double) -> Bool {
        value.isFinite && value >= 0 && value <= maximum
    }
}
