import CodexAppServerProtocol
import CodexRuntime
import Darwin
import Foundation

extension AppServerProbeRunner {
    static func makeReport(
        capabilities: CodexCapabilityReport,
        profileSecurity: ProfileSecurity,
        profiles: FirstPass,
        resumed: ResumePass,
    ) -> AppServerProbeReport {
        let methods = Dictionary(uniqueKeysWithValues: RequiredAppServerCapability.appServerProbeRequirements.map {
            ($0.method, capabilities.availability(of: $0.method))
        })
        return AppServerProbeReport(
            generatedAt: Date(),
            capability: CapabilityProbeEvidence(
                cliVersion: capabilities.cliVersion,
                source: capabilities.source,
                requiredMethods: methods,
                stableMethodCount: capabilities.stableMethods.count,
                experimentalMethodCount: capabilities.experimentalMethods.count,
            ),
            profiles: [
                finalizedEvidence(
                    profiles.source.evidence,
                    credentials: profileSecurity.sourceCredentials,
                    ownThreadListed: resumed.sourceListed,
                ),
                finalizedEvidence(
                    profiles.target.evidence,
                    credentials: profileSecurity.targetCredentials,
                    ownThreadListed: resumed.targetListed,
                ),
            ],
            isolation: isolationEvidence(
                profileSecurity: profileSecurity,
                profiles: profiles,
                resumed: resumed,
            ),
            handoff: HandoffProbeEvidence(
                targetThreadWasNew: profiles.source.threadID != profiles.target.threadID,
                injectItemsSucceeded: true,
                targetResumedAfterInjection: resumed.targetResumed,
                markerPresentAfterResume: resumed.markerPresent || profiles.markerReadBeforeRestart,
            ),
            containsSensitiveAccountValues: false,
        )
    }

    private static func finalizedEvidence(
        _ evidence: ProfileProbeEvidence,
        credentials: CodexCredentialsFileMetadata,
        ownThreadListed: Bool,
    ) -> ProfileProbeEvidence {
        ProfileProbeEvidence(
            profile: evidence.profile,
            initializedHomeMatches: evidence.initializedHomeMatches,
            credentialsPrivate: credentials.ownerID == getuid()
                && credentials.linkCount == 1
                && credentials.permissions == 0o600,
            accountTypePresent: evidence.accountTypePresent,
            authenticated: evidence.authenticated,
            modelCount: evidence.modelCount,
            defaultModelCount: evidence.defaultModelCount,
            usage: evidence.usage,
            tokenUsage: evidence.tokenUsage,
            ownThreadListed: ownThreadListed,
            threadRead: evidence.threadRead,
            instructionSourceCount: evidence.instructionSourceCount,
        )
    }

    private static func isolationEvidence(
        profileSecurity: ProfileSecurity,
        profiles: FirstPass,
        resumed: ResumePass,
    ) -> IsolationProbeEvidence {
        IsolationProbeEvidence(
            distinctHomes: profileSecurity.distinctHomes,
            distinctAccountIdentities: profiles.source.accountSignature.isDifferentAuthenticatedIdentity(
                from: profiles.target.accountSignature,
            ),
            distinctAccountIdentitiesAfterRestart: resumed.sourceAccount.isDifferentAuthenticatedIdentity(
                from: resumed.targetAccount,
            ),
            accountIdentityComparison: profiles.source.accountSignature.comparisonStatus(
                against: profiles.target.accountSignature,
            ),
            sourceHiddenFromTarget: !profiles.targetSeesSource && !resumed.targetSeesSource,
            targetHiddenFromSource: !profiles.sourceSeesTarget && !resumed.sourceSeesTarget,
            sourceAccountUnchangedAfterTargetActivity: profiles.source.accountSignature == profiles.accountAfterTarget,
            sourceAccountUnchangedAfterRestart: profiles.source.accountSignature == resumed.sourceAccount,
            targetAccountUnchangedAfterRestart: profiles.target.accountSignature == resumed.targetAccount,
            sourceResumedAfterProcessRestart: resumed.sourceResumed,
            targetResumedAfterProcessRestart: resumed.targetResumed,
        )
    }
}
