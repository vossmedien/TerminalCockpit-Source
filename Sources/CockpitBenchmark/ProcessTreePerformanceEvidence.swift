import Foundation

enum ProcessTreeReleaseBudgets {
    // This is additive to the existing 250 MiB app-only ceiling: it normalizes
    // the complete benchmark + Codex descendant tree across every scale.
    static let maximumRSSKilobytesPerSession = 256 * 1024
    static let maximumIdleCPUPercentPerSession = 5.0
}

extension ScaleEvidence {
    var measurementsAreValid: Bool {
        guard sessionCount > 0,
              finiteNonnegativeMeasurements,
              integerMeasurementsAreValid,
              processCoverageIsValid,
              componentTotalsAreConsistent,
              normalizedTotalsAreConsistent
        else {
            return false
        }
        return true
    }
}

private extension ScaleEvidence {
    var finiteNonnegativeMeasurements: Bool {
        let values = [
            readyMillisecondsP95,
            inputMillisecondsP50,
            inputMillisecondsP95,
            inputMillisecondsMax,
            appCPUPercentAverage,
            childCPUPercentAverage,
            totalCPUPercentAverage,
            totalCPUPercentMax,
            normalizedTotalRSSKilobytesPerSessionMax,
            normalizedTotalCPUPercentPerSessionAverage,
            mainThreadDelayMillisecondsMax,
        ]
        return values.allSatisfy { $0.isFinite && $0 >= 0 }
    }

    var integerMeasurementsAreValid: Bool {
        appRSSKilobytesMax >= 0
            && childRSSKilobytesMax >= 0
            && totalRSSKilobytesMax >= 0
            && processCountMinimum > 0
            && processCountMaximum >= processCountMinimum
            && boundSessionRootCountMinimum == sessionCount
            && boundSessionGroupCountMinimum == sessionCount
            && idleCPUTimeWindowMillisecondsMinimum.isFinite
            && idleCPUTimeWindowMillisecondsMinimum > 0
            && idleCPUTimeWindowMillisecondsMaximum.isFinite
            && idleCPUTimeWindowMillisecondsMaximum >= idleCPUTimeWindowMillisecondsMinimum
    }

    var processCoverageIsValid: Bool {
        // Every sample binds every known session root and its dedicated group;
        // process count also contains the benchmark root.
        processCountMinimum >= sessionCount + 1
            && boundSessionRootCountMinimum == sessionCount
            && boundSessionGroupCountMinimum == sessionCount
    }

    var componentTotalsAreConsistent: Bool {
        let rssSum = appRSSKilobytesMax.addingReportingOverflow(childRSSKilobytesMax)
        guard !rssSum.overflow,
              totalRSSKilobytesMax >= max(appRSSKilobytesMax, childRSSKilobytesMax),
              totalRSSKilobytesMax <= rssSum.partialValue,
              approximatelyEqual(
                  totalCPUPercentAverage,
                  appCPUPercentAverage + childCPUPercentAverage,
              ),
              totalCPUPercentMax >= totalCPUPercentAverage
              || approximatelyEqual(totalCPUPercentMax, totalCPUPercentAverage)
        else {
            return false
        }
        return true
    }

    var normalizedTotalsAreConsistent: Bool {
        approximatelyEqual(
            normalizedTotalRSSKilobytesPerSessionMax,
            Double(totalRSSKilobytesMax) / Double(sessionCount),
        )
            && approximatelyEqual(
                normalizedTotalCPUPercentPerSessionAverage,
                totalCPUPercentAverage / Double(sessionCount),
            )
    }

    func approximatelyEqual(_ left: Double, _ right: Double) -> Bool {
        guard left.isFinite, right.isFinite else { return false }
        let scale = max(1, max(abs(left), abs(right)))
        return abs(left - right) <= scale * 1e-12
    }
}
