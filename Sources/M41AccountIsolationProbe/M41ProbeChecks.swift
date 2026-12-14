import AccountRuntimeAdapter
import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import Foundation

extension M41ProbeRunner {
    func probeInvalidRefresh(_ context: M41ProbeContext) async -> CodexAccountStatus {
        let client = AppServerAccountAuthenticator(
            executableURL: context.executable,
            profile: M41ProbeSupport.runtimeProfile(
                home: context.temporaryRoot.appending(path: "Unauthenticated"),
                logs: context.temporaryRoot.appending(path: "InvalidLogs"),
            ),
        )
        let status = await client.status(refreshToken: true)
        await client.stop()
        return status
    }

    func makeReport(
        context: M41ProbeContext,
        isolation: M41IsolationResult,
        invalidStatus: CodexAccountStatus,
        cliVersion: String,
    ) -> M41ProbeReport {
        let signedInA = M41ProbeSupport.signedIn(isolation.statusA)
        let signedInB = M41ProbeSupport.signedIn(isolation.statusB)
        return M41ProbeReport(
            cliVersion: cliVersion,
            bothAccountsSignedIn: signedInA && signedInB,
            accountASignedIn: signedInA,
            accountBSignedIn: signedInB,
            identitiesAreDistinct: M41ProbeSupport.distinctIdentities(isolation.statusA, isolation.statusB),
            profileHomesAreDistinct: context.profileAHome != context.profileBHome,
            profileDirectoriesArePrivate: M41ProbeSupport.privateDirectory(context.profileAHome)
                && M41ProbeSupport.privateDirectory(context.profileBHome),
            credentialsRestrictedAndProductLinksRejected: credentialsAreSafe(context),
            parallelThreadsStayedIsolated: isolation.rejectedByA && isolation.rejectedByB,
            accountAListedOwnThread: isolation.listedA.contains(isolation.threadA),
            accountBListedOwnThread: isolation.listedB.contains(isolation.threadB),
            accountAListedForeignThread: isolation.listedA.contains(isolation.threadB),
            accountBListedForeignThread: isolation.listedB.contains(isolation.threadA),
            accountARejectedForeignThread: isolation.rejectedByA,
            accountBRejectedForeignThread: isolation.rejectedByB,
            cleanupArchivedBothThreads: isolation.cleanupSucceeded,
            invalidRefreshRequiresRelogin: M41ProbeSupport.requiresRelogin(invalidStatus),
            preciseReloginMessage: M41ProbeSupport.reloginMessage(invalidStatus).contains("erneut anmelden"),
            emittedIdentityOrToken: false,
        )
    }

    private func credentialsAreSafe(_ context: M41ProbeContext) -> Bool {
        M41ProbeSupport.privateRegularAuth(in: context.profileAHome)
            && M41ProbeSupport.privateRegularAuth(in: context.profileBHome)
            && M41ProbeSupport.productProfileRejectsCredentialLink(
                in: context.temporaryRoot,
                target: context.globalHome.appending(path: "auth.json"),
            )
    }
}
