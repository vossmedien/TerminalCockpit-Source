import CodexRuntime
import Foundation

struct BenchmarkOptionsEvidence: Codable, Equatable, Sendable {
    let sessionCounts: [Int]
    let readinessProbe: Bool
    let sampleCount: Int
    let inputIterations: Int
    let idleSettleSeconds: Int
    let idleCPUTimeWindowMilliseconds: Int
    let idleCPUMeasurementMethod: String
    let launchStaggerMilliseconds: Int
    let readyTimeoutSeconds: Int
    let expectedCodexVersion: String
    let benchmarkSHA256: String
    let expectedSourceRevision: String

    init(options: BenchmarkOptions) {
        sessionCounts = options.sessionCounts
        readinessProbe = options.readinessProbe
        sampleCount = options.sampleCount
        inputIterations = options.inputIterations
        idleSettleSeconds = options.idleSettleSeconds
        idleCPUTimeWindowMilliseconds = options.idleCPUTimeWindowMilliseconds
        idleCPUMeasurementMethod = "monotonic_process_cpu_time_delta"
        launchStaggerMilliseconds = options.launchStaggerMilliseconds
        readyTimeoutSeconds = options.readyTimeoutSeconds
        expectedCodexVersion = options.expectedCodexVersion
        benchmarkSHA256 = options.benchmarkSHA256
        expectedSourceRevision = options.expectedSourceRevision
    }
}

struct ExecutableIdentityEvidence: Codable, Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: UInt64
    let modificationTime: TimeInterval

    init(identity: CodexExecutableIdentity) {
        device = identity.device
        inode = identity.inode
        size = identity.size
        modificationTime = identity.modificationTime
    }

    init(device: UInt64, inode: UInt64, size: UInt64, modificationTime: TimeInterval) {
        self.device = device
        self.inode = inode
        self.size = size
        self.modificationTime = modificationTime
    }
}

struct SourceEvidence: Codable, Equatable, Sendable {
    let expectedRevision: String
    let actualRevision: String
    let revisionMatched: Bool
    let trackedTreeClean: Bool
    let indexFlagsClean: Bool
}

struct BenchmarkArtifactEvidence: Codable, Equatable, Sendable {
    let canonicalPathSHA256: String
    let contentSHA256: String
    let identity: ExecutableIdentityEvidence
}

struct EnvironmentEvidence: Codable, Equatable, Sendable {
    let macOSVersion: String
    let hardware: String
    let memoryBytes: UInt64
    let codexVersion: String
    let buildConfiguration: String
    let codexTrust: String
    let codexExecutableIdentity: ExecutableIdentityEvidence
    let benchmarkArtifact: BenchmarkArtifactEvidence
    let source: SourceEvidence
}

struct RuntimeEvidence: Codable, Equatable, Sendable {
    let officialExecutableValidated: Bool
    let codexVersionMatched: Bool
    let privateProfileValidated: Bool
    let profileIdentityStableAfterRun: Bool
    let executableIdentityStableAfterRun: Bool
    let benchmarkArtifactStableAfterRun: Bool
    let sourceBindingStableAfterRun: Bool
    let workingDirectoryStableAfterRun: Bool
    let secureExclusiveReportDestination: Bool
}

/// Sanitised readiness-only evidence. It intentionally retains classifications, not terminal content.
struct ReadinessProbeEvidence: Codable, Equatable, Sendable {
    let sessionCount: Int
    let startedSessionCount: Int
    let authenticatedReadySessionCount: Int
    let observations: [BenchmarkReadinessObservation]
    let mainThreadDelayMillisecondsMax: Double
    let mainThreadDelaysOver100Milliseconds: Int
    let lifecycle: LifecycleEvidence
    let errors: [BenchmarkIssue]
}

struct BenchmarkReadinessObservation: Codable, Equatable, Sendable {
    let sessionIndex: Int
    let state: BenchmarkTUIScreenState
    let signals: BenchmarkTUISignalEvidence
    let outputQuiet: Bool
}

struct LifecycleEvidence: Codable, Equatable, Sendable {
    let trackedProcessCount: Int
    let gracefulExitCount: Int
    let forcedExitCount: Int
    let remainingProcessCount: Int
    /// A fixed local failure class; it never includes process names, paths, or user content.
    let failureCode: BenchmarkLifecycleFailureCode?

    var passed: Bool {
        trackedProcessCount > 0
            && gracefulExitCount >= 0
            && forcedExitCount >= 0
            && remainingProcessCount >= 0
            && gracefulExitCount + forcedExitCount == trackedProcessCount
            && remainingProcessCount == 0
            && failureCode == nil
    }
}

enum BenchmarkLifecycleFailureCode: String, Codable, Equatable, Sendable {
    case processTreeMissing = "process_tree_missing"
    case processListCommandFailed = "process_list_command_failed"
    case processListParseFailed = "process_list_parse_failed"
    case processIdentityMismatch = "process_identity_mismatch"
    case processIdentityUnavailable = "process_identity_unavailable"
    case unsafeProcessGroup = "unsafe_process_group"
    case wrapperStillExecuting = "wrapper_still_executing"
    case unexpected
}

struct DeferredProductGate: Codable, Equatable, Sendable {
    let identifier: String
    let ownerMilestone: String
    let status: String

    static let required: [Self] = [
        .init(identifier: "cold_start_to_usable_ui", ownerMilestone: "M8.1", status: "pending_product_harness"),
        .init(
            identifier: "restore_50_projects_100_sessions",
            ownerMilestone: "M8.1",
            status: "pending_product_harness",
        ),
        .init(
            identifier: "attached_view_frame_pacing_60_fps",
            ownerMilestone: "M8.1",
            status: "pending_product_harness",
        ),
    ]
}

enum BenchmarkIssueCode: String, Codable, Sendable {
    case burstFailed = "burst_failed"
    case burstTimedOut = "burst_timed_out"
    case inputFailed = "input_failed"
    case interactiveReadyUnverified = "interactive_ready_unverified"
    case launchFailed = "launch_failed"
    case launchValidationFailed = "launch_validation_failed"
    case lifecycleCleanupFailed = "lifecycle_cleanup_failed"
    case loginRequired = "login_required"
    case processExitedBeforeReady = "process_exited_before_ready"
    case processBindingFailed = "process_binding_failed"
    case processSampleFailed = "process_sample_failed"
    case processSampleAppIdentityChanged = "process_sample_app_identity_changed"
    case processSampleInvalidMetrics = "process_sample_invalid_metrics"
    case processSampleInvalidWindow = "process_sample_invalid_window"
    case processSampleMissingIdentity = "process_sample_missing_identity"
    case processSampleNonMonotonicCPUTime = "process_sample_non_monotonic_cpu_time"
    case processSampleProcessSetChanged = "process_sample_process_set_changed"
    case processSampleTreeIdentityMismatch = "process_sample_tree_identity_mismatch"
    case processSampleTreeIdentityUnavailable = "process_sample_tree_identity_unavailable"
    case processSampleTreeMissingRoot = "process_sample_tree_missing_root"
    case processSampleTreeProcessListCommandFailed = "process_sample_tree_process_list_command_failed"
    case processSampleTreeProcessListParseFailed = "process_sample_tree_process_list_parse_failed"
    case processSampleTreeUnsafeProcessGroup = "process_sample_tree_unsafe_process_group"
    case processSampleTreeWrapperStillExecuting = "process_sample_tree_wrapper_still_executing"
    case processSampleUnexpected = "process_sample_unexpected"
    case readyTimedOut = "ready_timed_out"
    case trustRequired = "trust_required"
    case unclassifiedScreen = "unclassified_screen"
}

extension BenchmarkIssueCode {
    static func processSampleFailure(_ error: any Error) -> Self {
        switch error {
        case let error as BenchmarkIdleProcessSampleError: processSampleFailure(error)
        case let error as BenchmarkProcessTreeError: processTreeFailure(error)
        default: .processSampleUnexpected
        }
    }

    private static func processSampleFailure(_ error: BenchmarkIdleProcessSampleError) -> Self {
        switch error {
        case .appIdentityChanged: .processSampleAppIdentityChanged
        case .invalidMetrics: .processSampleInvalidMetrics
        case .invalidWindow: .processSampleInvalidWindow
        case .missingIdentity: .processSampleMissingIdentity
        case .nonMonotonicCPUTime: .processSampleNonMonotonicCPUTime
        case .processSetChanged: .processSampleProcessSetChanged
        }
    }

    private static func processTreeFailure(_ error: BenchmarkProcessTreeError) -> Self {
        switch error {
        case .identityUnavailable: .processSampleTreeIdentityUnavailable
        case .missingRoot: .processSampleTreeMissingRoot
        case .processListCommandFailed: .processSampleTreeProcessListCommandFailed
        case .processListParseFailed: .processSampleTreeProcessListParseFailed
        case .processIdentityMismatch: .processSampleTreeIdentityMismatch
        case .unsafeProcessGroup: .processSampleTreeUnsafeProcessGroup
        case .wrapperStillExecuting: .processSampleTreeWrapperStillExecuting
        }
    }
}

struct BenchmarkIssue: Codable, Equatable, Sendable {
    let code: BenchmarkIssueCode
    let sessionIndex: Int?
    let iteration: Int?

    init(_ code: BenchmarkIssueCode, sessionIndex: Int? = nil, iteration: Int? = nil) {
        self.code = code
        self.sessionIndex = sessionIndex
        self.iteration = iteration
    }
}
