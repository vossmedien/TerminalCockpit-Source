import Foundation

extension ScaleEvidence {
    func recognizingScreen(_ milliseconds: Double?) -> Self {
        var copy = self
        copy.screenRecognizedMillisecondsP95 = milliseconds
        return copy
    }
}

struct ScaleEvidence: Codable, Equatable, Sendable {
    let sessionCount: Int
    let startedSessionCount: Int
    let authenticatedReadySessionCount: Int
    let launchIdentityValidationCount: Int
    let readyMillisecondsP95: Double
    /// Additional, ungated: time until the full start screen was first recognised, before the quiet wait
    /// (TC#356: the "ready" definition around Codex 0.177.4's start animation is undecided). Nil when absent.
    var screenRecognizedMillisecondsP95: Double?
    let inputMillisecondsP50: Double
    let inputMillisecondsP95: Double
    let inputMillisecondsMax: Double
    let expectedInputSampleCount: Int
    let actualInputSampleCount: Int
    let appRSSKilobytesMax: Int
    let childRSSKilobytesMax: Int
    let totalRSSKilobytesMax: Int
    let footprint: BenchmarkFootprintEvidence?
    let appCPUPercentAverage: Double
    let childCPUPercentAverage: Double
    let totalCPUPercentAverage: Double
    let totalCPUPercentMax: Double
    let processCountMinimum: Int
    let processCountMaximum: Int
    let boundSessionRootCountMinimum: Int
    let boundSessionGroupCountMinimum: Int
    let idleCPUTimeWindowMillisecondsMinimum: Double
    let idleCPUTimeWindowMillisecondsMaximum: Double
    let normalizedTotalRSSKilobytesPerSessionMax: Double
    let normalizedTotalCPUPercentPerSessionAverage: Double
    let idleSettleSeconds: Int
    let idleCPUTimeWindowMilliseconds: Int
    let expectedIdleSampleCount: Int
    let actualIdleSampleCount: Int
    let launchStaggerMilliseconds: Int
    let readyTimeoutSeconds: Int
    let mainThreadDelayMillisecondsMax: Double
    let mainThreadDelaysOver100Milliseconds: Int
    let unclassifiedTUISignals: [BenchmarkTUISignalEvidence]
    let lifecycle: LifecycleEvidence
    let errors: [BenchmarkIssue]

    var evidenceComplete: Bool {
        sessionCount > 0
            && startedSessionCount == sessionCount
            && authenticatedReadySessionCount == sessionCount
            && launchIdentityValidationCount == sessionCount
            && actualInputSampleCount == expectedInputSampleCount
            && actualIdleSampleCount == expectedIdleSampleCount
            && mainThreadDelaysOver100Milliseconds == 0
            && measurementsAreValid
            && lifecycle.trackedProcessCount >= sessionCount
            && lifecycle.passed
            && errors.isEmpty
    }

    func matches(options: BenchmarkOptionsEvidence) -> Bool {
        expectedInputSampleCount == sessionCount * options.inputIterations
            && expectedIdleSampleCount == options.sampleCount
            && idleSettleSeconds == options.idleSettleSeconds
            && idleCPUTimeWindowMilliseconds == options.idleCPUTimeWindowMilliseconds
            && idleCPUTimeWindowMillisecondsMinimum >= Double(options.idleCPUTimeWindowMilliseconds)
            && launchStaggerMilliseconds == options.launchStaggerMilliseconds
            && readyTimeoutSeconds == options.readyTimeoutSeconds
    }
}

struct BurstEvidence: Codable, Equatable, Sendable {
    let lineCount: Int
    let elapsedMilliseconds: Double
    let mainThreadDelayMillisecondsMax: Double
    let mainThreadDelaysOver100Milliseconds: Int
    let markerVisible: Bool
    let lifecycle: LifecycleEvidence
    let errors: [BenchmarkIssue]

    var evidenceComplete: Bool {
        lineCount == 10000
            && markerVisible
            && elapsedMilliseconds.isFinite
            && elapsedMilliseconds >= 0
            && mainThreadDelayMillisecondsMax.isFinite
            && mainThreadDelayMillisecondsMax >= 0
            && mainThreadDelaysOver100Milliseconds == 0
            && lifecycle.passed
            && errors.isEmpty
    }
}

struct BenchmarkReport: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 4

    let schemaVersion: Int
    let generatedAt: Date
    let options: BenchmarkOptionsEvidence
    let environment: EnvironmentEvidence
    let runtime: RuntimeEvidence
    let scales: [ScaleEvidence]
    let burst: BurstEvidence
    let releaseBudgets: ReleaseBudgetEvidence
    let deferredProductGates: [DeferredProductGate]
    let passed: Bool
    let fullRoadmapPerformanceGatePassed: Bool

    init(
        generatedAt: Date,
        options: BenchmarkOptionsEvidence,
        environment: EnvironmentEvidence,
        runtime: RuntimeEvidence,
        scales: [ScaleEvidence],
        burst: BurstEvidence,
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.generatedAt = generatedAt
        self.options = options
        self.environment = environment
        self.runtime = runtime
        self.scales = scales
        self.burst = burst
        deferredProductGates = DeferredProductGate.required
        releaseBudgets = .evaluate(scales: scales, burst: burst)
        passed = Self.evaluateMeasuredScope(
            options: options,
            environment: environment,
            runtime: runtime,
            scales: scales,
            burst: burst,
        )
            && releaseBudgets.allMeasuredBudgetsMet
        fullRoadmapPerformanceGatePassed = passed && deferredProductGates.isEmpty
    }
}

private extension BenchmarkReport {
    static func evaluateMeasuredScope(
        options: BenchmarkOptionsEvidence,
        environment: EnvironmentEvidence,
        runtime: RuntimeEvidence,
        scales: [ScaleEvidence],
        burst: BurstEvidence,
    ) -> Bool {
        let expectedCounts = BenchmarkOptions.requiredSessionCounts
        let runtimePassed = runtime.officialExecutableValidated && runtime.codexVersionMatched
            && runtime.privateProfileValidated && runtime.profileIdentityStableAfterRun
            && runtime.executableIdentityStableAfterRun && runtime.benchmarkArtifactStableAfterRun
            && runtime.sourceBindingStableAfterRun && runtime.workingDirectoryStableAfterRun
            && runtime.secureExclusiveReportDestination
        return !options.readinessProbe
            && options.sessionCounts == expectedCounts
            && scales.map(\.sessionCount) == expectedCounts
            && scales.allSatisfy(\.evidenceComplete)
            && scales.allSatisfy { $0.matches(options: options) }
            && burst.evidenceComplete
            && runtimePassed
            && environmentBindingIsValid(options: options, environment: environment)
    }

    static func environmentBindingIsValid(
        options: BenchmarkOptionsEvidence,
        environment: EnvironmentEvidence,
    ) -> Bool {
        environment.buildConfiguration == "release"
            && environment.codexTrust == "official_openai_apple_silicon"
            && environment.codexVersion == options.expectedCodexVersion
            && validSHA256(environment.benchmarkArtifact.canonicalPathSHA256)
            && validSHA256(options.benchmarkSHA256)
            && environment.benchmarkArtifact.contentSHA256 == options.benchmarkSHA256
            && validSourceRevision(options.expectedSourceRevision)
            && environment.source.expectedRevision == options.expectedSourceRevision
            && environment.source.actualRevision == options.expectedSourceRevision
            && environment.source.revisionMatched
            && environment.source.trackedTreeClean
            && environment.source.indexFlagsClean
    }

    static func validSHA256(_ value: String) -> Bool {
        let hexadecimal = CharacterSet(charactersIn: "0123456789abcdef")
        return value.count == 64 && value.unicodeScalars.allSatisfy(hexadecimal.contains)
    }

    static func validSourceRevision(_ value: String) -> Bool {
        let hexadecimal = CharacterSet(charactersIn: "0123456789abcdef")
        return (40 ... 64).contains(value.count)
            && value.unicodeScalars.allSatisfy(hexadecimal.contains)
    }
}

func percentile(_ values: [Double], fraction: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded(.up)))
    return sorted[index]
}

func milliseconds(_ duration: Duration) -> Double {
    let components = duration.components
    return (Double(components.seconds) + Double(components.attoseconds) / 1e18) * 1000
}
