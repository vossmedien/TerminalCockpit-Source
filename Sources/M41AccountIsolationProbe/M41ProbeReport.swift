import Foundation

struct M41ProbeReport: Codable {
    let cliVersion: String
    let bothAccountsSignedIn: Bool
    let accountASignedIn: Bool
    let accountBSignedIn: Bool
    let identitiesAreDistinct: Bool
    let profileHomesAreDistinct: Bool
    let profileDirectoriesArePrivate: Bool
    let credentialsRestrictedAndProductLinksRejected: Bool
    let parallelThreadsStayedIsolated: Bool
    let accountAListedOwnThread: Bool
    let accountBListedOwnThread: Bool
    let accountAListedForeignThread: Bool
    let accountBListedForeignThread: Bool
    let accountARejectedForeignThread: Bool
    let accountBRejectedForeignThread: Bool
    let cleanupArchivedBothThreads: Bool
    let invalidRefreshRequiresRelogin: Bool
    let preciseReloginMessage: Bool
    let emittedIdentityOrToken: Bool

    var passed: Bool {
        bothAccountsSignedIn && identitiesAreDistinct && profileHomesAreDistinct
            && profileDirectoriesArePrivate && credentialsRestrictedAndProductLinksRejected
            && parallelThreadsStayedIsolated && cleanupArchivedBothThreads
            && invalidRefreshRequiresRelogin && preciseReloginMessage
            && !emittedIdentityOrToken
    }
}
