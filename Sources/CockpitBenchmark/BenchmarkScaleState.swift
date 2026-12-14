import Foundation

struct BenchmarkScaleRunState {
    var started: [Int: ContinuousClock.Instant] = [:]
    var rootIdentifiers: [Int32] = []
    var processTree: BenchmarkProcessTree?
    var processTreeFailure: BenchmarkLifecycleFailureCode?
    var launchIdentityValidationCount = 0
    var issues: [BenchmarkIssue] = []
}

struct BenchmarkScaleTotals {
    let rss: Int
    let cpuAverage: Double
    let cpuMaximum: Double
    let normalizedRSS: Double
    let normalizedCPU: Double
}
