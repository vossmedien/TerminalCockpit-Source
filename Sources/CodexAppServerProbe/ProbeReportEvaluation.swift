import CodexAppServerProtocol
import Foundation

extension AppServerProbeReport {
    init(
        generatedAt: Date,
        expectedCLIVersion: String,
        capability: CapabilityProbeEvidence,
        profiles: [ProfileProbeEvidence],
        isolation: IsolationProbeEvidence,
        handoff: HandoffProbeEvidence,
        containsSensitiveAccountValues: Bool,
        passed: Bool,
        failureReasons: [AppServerProbeFailureReason],
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.generatedAt = generatedAt
        self.expectedCLIVersion = expectedCLIVersion
        self.capability = capability
        self.profiles = profiles
        self.isolation = isolation
        self.handoff = handoff
        self.containsSensitiveAccountValues = containsSensitiveAccountValues
        self.passed = passed
        self.failureReasons = failureReasons
    }

    static func failureReasons(
        for report: Self,
        expectedCLIVersion: String,
    ) -> [AppServerProbeFailureReason] {
        var reasons: [AppServerProbeFailureReason] = []
        appendCapabilityFailures(report, expectedCLIVersion: expectedCLIVersion, to: &reasons)
        appendProfileFailures(report, to: &reasons)
        appendIsolationFailures(report, to: &reasons)
        appendHandoffFailures(report, to: &reasons)
        if report.containsSensitiveAccountValues {
            reasons.append(.sensitiveAccountValuesDetected)
        }
        return reasons
    }

    static func appendCapabilityFailures(
        _ report: Self,
        expectedCLIVersion: String,
        to reasons: inout [AppServerProbeFailureReason],
    ) {
        if expectedCLIVersion.isEmpty {
            reasons.append(.expectedCLIVersionMissing)
        } else if report.capability.cliVersion != expectedCLIVersion {
            reasons.append(.cliVersionMismatch)
        }
        if report.capability.source != .generatedSchema {
            reasons.append(.capabilitySchemaNotGenerated)
        }
        let expectedMethods = Set(RequiredAppServerCapability.appServerProbeRequirements.map(\.method))
        if Set(report.capability.requiredMethods.keys) != expectedMethods
            || report.capability.requiredMethods.values.contains(where: { $0 != .stable })
            || report.capability.stableMethodCount < expectedMethods.count
            || report.capability.stableMethodCount < 0
            || report.capability.experimentalMethodCount < 0 {
            reasons.append(.requiredMethodsNotStable)
        }
    }

    static func appendProfileFailures(
        _ report: Self,
        to reasons: inout [AppServerProbeFailureReason],
    ) {
        if report.profiles.count != 2 {
            reasons.append(.profileCountMismatch)
        }
        if !report.profiles.allSatisfy({ $0.authenticated && $0.accountTypePresent }) {
            reasons.append(.profileAuthenticationMissing)
        }
        if !report.profiles.allSatisfy(\.credentialsPrivate) {
            reasons.append(.profileCredentialsNotPrivate)
        }
        let distinctProfileLabels = Set(report.profiles.map(\.profile)).count == 2
        if !report.isolation.distinctHomes
            || !distinctProfileLabels
            || !report.profiles.allSatisfy(\.initializedHomeMatches) {
            reasons.append(.profileHomesNotIsolated)
        }
        if !report.profiles.allSatisfy({ $0.modelCount > 0 && $0.defaultModelCount == 1 }) {
            reasons.append(.modelEvidenceMissing)
        }
        appendUsageFailures(report.profiles, generatedAt: report.generatedAt, to: &reasons)
        if !report.profiles.allSatisfy({ $0.ownThreadListed && $0.threadRead }) {
            reasons.append(.ownThreadEvidenceMissing)
        }
    }

    static func appendUsageFailures(
        _ profiles: [ProfileProbeEvidence],
        generatedAt: Date,
        to reasons: inout [AppServerProbeFailureReason],
    ) {
        let hasAllEvidence = profiles.allSatisfy { $0.usage != nil && $0.tokenUsage != nil }
        if !hasAllEvidence {
            reasons.append(.usageEvidenceMissing)
            return
        }
        if !profiles.allSatisfy({ hasValidUsageEvidence($0, generatedAt: generatedAt) }) {
            reasons.append(.usageFreshnessInvalid)
        }
    }

    static func hasValidUsageEvidence(_ profile: ProfileProbeEvidence, generatedAt: Date) -> Bool {
        guard let usage = profile.usage, let tokenUsage = profile.tokenUsage else { return false }
        return usage.source == "Codex app-server · account/rateLimits/read"
            && usage.fetchedAt < usage.staleAt
            && usage.fetchedAt <= generatedAt
            && generatedAt < usage.staleAt
            && usage.freshAtFetch
            && usage.staleAfterDeadline
            && usage.bucketCount > 0
            && usage.hasPrimaryWindow
            && tokenUsage.source == "Codex app-server · account/usage/read"
            && tokenUsage.fetchedAt < tokenUsage.staleAt
            && tokenUsage.fetchedAt <= generatedAt
            && generatedAt < tokenUsage.staleAt
            && tokenUsage.freshAtFetch
            && tokenUsage.staleAfterDeadline
            && tokenUsage.availableSummaryMetricCount > 0
    }

    static func appendIsolationFailures(
        _ report: Self,
        to reasons: inout [AppServerProbeFailureReason],
    ) {
        if !report.isolation.distinctAccountIdentities
            || !report.isolation.distinctAccountIdentitiesAfterRestart {
            reasons.append(.accountIdentitiesNotDistinct)
        }
        if !report.isolation.sourceHiddenFromTarget || !report.isolation.targetHiddenFromSource {
            reasons.append(.crossProfileVisibilityDetected)
        }
        if !report.isolation.sourceAccountUnchangedAfterTargetActivity {
            reasons.append(.sourceIdentityChanged)
        }
        if !report.isolation.sourceAccountUnchangedAfterRestart
            || !report.isolation.targetAccountUnchangedAfterRestart {
            reasons.append(.accountIdentityChangedAfterRestart)
        }
        if !report.isolation.sourceResumedAfterProcessRestart
            || !report.isolation.targetResumedAfterProcessRestart {
            reasons.append(.resumeEvidenceMissing)
        }
    }

    static func appendHandoffFailures(
        _ report: Self,
        to reasons: inout [AppServerProbeFailureReason],
    ) {
        if !report.handoff.targetThreadWasNew {
            reasons.append(.handoffTargetNotNew)
        }
        if !report.handoff.injectItemsSucceeded {
            reasons.append(.handoffInjectionFailed)
        }
        if !report.handoff.targetResumedAfterInjection {
            reasons.append(.handoffTargetResumeFailed)
        }
    }
}
