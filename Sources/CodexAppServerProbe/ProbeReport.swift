import CodexAppServerProtocol
import Foundation

struct UsageProbeEvidence: Codable, Sendable {
    let source: String
    let fetchedAt: Date
    let staleAt: Date
    let freshAtFetch: Bool
    let staleAfterDeadline: Bool
    let bucketCount: Int
    let hasPrimaryWindow: Bool
}

struct TokenUsageProbeEvidence: Codable, Sendable {
    let source: String
    let fetchedAt: Date
    let staleAt: Date
    let freshAtFetch: Bool
    let staleAfterDeadline: Bool
    let availableSummaryMetricCount: Int
    let dailyBucketCount: Int?
}

struct ProfileProbeEvidence: Codable, Sendable {
    let profile: String
    let initializedHomeMatches: Bool
    let credentialsPrivate: Bool
    let accountTypePresent: Bool
    let authenticated: Bool
    let modelCount: Int
    let defaultModelCount: Int
    let usage: UsageProbeEvidence?
    let tokenUsage: TokenUsageProbeEvidence?
    let ownThreadListed: Bool
    let threadRead: Bool
    let instructionSourceCount: Int
}

struct IsolationProbeEvidence: Codable, Sendable {
    let distinctHomes: Bool
    let distinctAccountIdentities: Bool
    let distinctAccountIdentitiesAfterRestart: Bool
    let accountIdentityComparison: String
    let sourceHiddenFromTarget: Bool
    let targetHiddenFromSource: Bool
    let sourceAccountUnchangedAfterTargetActivity: Bool
    let sourceAccountUnchangedAfterRestart: Bool
    let targetAccountUnchangedAfterRestart: Bool
    let sourceResumedAfterProcessRestart: Bool
    let targetResumedAfterProcessRestart: Bool
}

struct HandoffProbeEvidence: Codable, Sendable {
    let targetThreadWasNew: Bool
    let injectItemsSucceeded: Bool
    let targetResumedAfterInjection: Bool
    let markerPresentAfterResume: Bool
}

struct CapabilityProbeEvidence: Codable, Sendable {
    let cliVersion: String
    let source: CapabilitySource
    let requiredMethods: [String: MethodAvailability]
    let stableMethodCount: Int
    let experimentalMethodCount: Int
}

enum AppServerProbeFailureReason: String, Codable, CaseIterable, Sendable {
    case accountIdentitiesNotDistinct = "account_identities_not_distinct"
    case accountIdentityChangedAfterRestart = "account_identity_changed_after_restart"
    case capabilitySchemaNotGenerated = "capability_schema_not_generated"
    case cliVersionMismatch = "cli_version_mismatch"
    case crossProfileVisibilityDetected = "cross_profile_visibility_detected"
    case expectedCLIVersionMissing = "expected_cli_version_missing"
    case handoffInjectionFailed = "handoff_injection_failed"
    case handoffTargetNotNew = "handoff_target_not_new"
    case handoffTargetResumeFailed = "handoff_target_resume_failed"
    case modelEvidenceMissing = "model_evidence_missing"
    case ownThreadEvidenceMissing = "own_thread_evidence_missing"
    case probeExecutionFailed = "probe_execution_failed"
    case profileAuthenticationMissing = "profile_authentication_missing"
    case profileCountMismatch = "profile_count_mismatch"
    case profileCredentialsNotPrivate = "profile_credentials_not_private"
    case profileHomesNotIsolated = "profile_homes_not_isolated"
    case reportNotEvaluated = "report_not_evaluated"
    case requiredMethodsNotStable = "required_methods_not_stable"
    case resumeEvidenceMissing = "resume_evidence_missing"
    case sensitiveAccountValuesDetected = "sensitive_account_values_detected"
    case sourceIdentityChanged = "source_identity_changed"
    case usageEvidenceMissing = "usage_evidence_missing"
    case usageFreshnessInvalid = "usage_freshness_invalid"
}

struct AppServerProbeReport: Codable, Sendable {
    static let currentSchemaVersion = 3

    let schemaVersion: Int
    let generatedAt: Date
    let expectedCLIVersion: String
    let capability: CapabilityProbeEvidence
    let profiles: [ProfileProbeEvidence]
    let isolation: IsolationProbeEvidence
    let handoff: HandoffProbeEvidence
    let containsSensitiveAccountValues: Bool
    let passed: Bool
    let failureReasons: [AppServerProbeFailureReason]

    init(
        generatedAt: Date,
        capability: CapabilityProbeEvidence,
        profiles: [ProfileProbeEvidence],
        isolation: IsolationProbeEvidence,
        handoff: HandoffProbeEvidence,
        containsSensitiveAccountValues: Bool,
    ) {
        self.init(
            generatedAt: generatedAt,
            expectedCLIVersion: "",
            capability: capability,
            profiles: profiles,
            isolation: isolation,
            handoff: handoff,
            containsSensitiveAccountValues: containsSensitiveAccountValues,
            passed: false,
            failureReasons: [.reportNotEvaluated],
        )
    }

    func evaluated(expectedCLIVersion: String) -> Self {
        let reasons = Self.failureReasons(for: self, expectedCLIVersion: expectedCLIVersion)
        return Self(
            generatedAt: generatedAt,
            expectedCLIVersion: expectedCLIVersion,
            capability: capability,
            profiles: profiles,
            isolation: isolation,
            handoff: handoff,
            containsSensitiveAccountValues: containsSensitiveAccountValues,
            passed: reasons.isEmpty,
            failureReasons: reasons,
        )
    }

    static func failedBeforeEvidence(
        expectedCLIVersion: String,
        generatedAt: Date = Date(),
    ) -> Self {
        Self(
            generatedAt: generatedAt,
            expectedCLIVersion: expectedCLIVersion,
            capability: CapabilityProbeEvidence(
                cliVersion: "",
                source: .conservativeFallback,
                requiredMethods: [:],
                stableMethodCount: 0,
                experimentalMethodCount: 0,
            ),
            profiles: [],
            isolation: IsolationProbeEvidence(
                distinctHomes: false,
                distinctAccountIdentities: false,
                distinctAccountIdentitiesAfterRestart: false,
                accountIdentityComparison: "unavailable",
                sourceHiddenFromTarget: false,
                targetHiddenFromSource: false,
                sourceAccountUnchangedAfterTargetActivity: false,
                sourceAccountUnchangedAfterRestart: false,
                targetAccountUnchangedAfterRestart: false,
                sourceResumedAfterProcessRestart: false,
                targetResumedAfterProcessRestart: false,
            ),
            handoff: HandoffProbeEvidence(
                targetThreadWasNew: false,
                injectItemsSucceeded: false,
                targetResumedAfterInjection: false,
                markerPresentAfterResume: false,
            ),
            containsSensitiveAccountValues: false,
            passed: false,
            failureReasons: [.probeExecutionFailed],
        )
    }
}
