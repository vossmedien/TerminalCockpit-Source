import Foundation

struct M43ProbeReport: Codable {
    let capturedAt: Date
    let distinctAuthenticatedAccounts: Bool
    let sourceAtUsageLimit: Bool
    let distinctThreadIDs: Bool
    let sourceStillPresent: Bool
    let sourceMetadataUnchanged: Bool
    let sourceHiddenFromTarget: Bool
    let targetHiddenFromSource: Bool
    let targetUsesRequestedAccount: Bool
    let targetUsesSourceDirectory: Bool
    let boundedVisibleContextTransferred: Bool
    let targetIdentifiesNewThread: Bool
    let targetAcceptedVerificationTurn: Bool
    let cleanupSucceeded: Bool

    var passed: Bool {
        distinctAuthenticatedAccounts && sourceAtUsageLimit && distinctThreadIDs
            && sourceStillPresent && sourceMetadataUnchanged
            && sourceHiddenFromTarget && targetHiddenFromSource
            && targetUsesRequestedAccount && targetUsesSourceDirectory
            && boundedVisibleContextTransferred && targetIdentifiesNewThread
            && targetAcceptedVerificationTurn
            && cleanupSucceeded
    }
}
