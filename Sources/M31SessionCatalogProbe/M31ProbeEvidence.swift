import Foundation

struct M31ProbeEvidence: Codable, Sendable {
    let generatedAt: Date
    let configuredAccountCount: Int
    let representedAccountCount: Int
    let sourceReferenceCount: Int
    let matchingSessionCount: Int
    let archivedSessionCount: Int
    let unavailableSessionCount: Int
    let realRefreshMilliseconds: Double
    let scaleReferenceCount: Int
    let warmLookupP95Milliseconds: Double
    let sourceFailures: Int
    let passed: Bool
}
