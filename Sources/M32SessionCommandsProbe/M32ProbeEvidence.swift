import Foundation

struct M32ProbeEvidence: Codable, Sendable {
    let generatedAt: Date
    let profile: String
    let threadStarted: Bool
    let threadRenamed: Bool
    let threadResumed: Bool
    let activeTurnAccepted: Bool
    let activeTurnInterrupted: Bool
    let postInterruptTurnCompleted: Bool
    let threadForked: Bool
    let forkRenamed: Bool
    let originalArchived: Bool
    let forkArchived: Bool
    let activeListCleaned: Bool
    let archivedListContainsBoth: Bool
    let commandDurationMilliseconds: Double
    let persistedIdentifiers: Bool
    let passed: Bool
}
