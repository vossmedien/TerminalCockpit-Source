import Foundation

struct CodexCoordinationConfigurationProof: Codable, Equatable, Sendable {
    let accountID: String
    let sessionID: String
    let threadID: String
    let workingDirectory: String
    let configurationHash: String
    let profileHash: String
}

extension CodexPersistentServerStore {
    func recordCoordinationConfiguration(
        _ proof: CodexCoordinationConfigurationProof, record expected: CodexPersistentServerRecord,
    ) throws {
        var current = try requireCoordinationRecord(expected, profileHash: proof.profileHash)
        current.coordinationConfiguration = proof
        try CodexPrivateRuntimeFile.replace(JSONEncoder().encode(current), at: recordURL)
    }

    func confirmsCoordinationConfiguration(
        _ proof: CodexCoordinationConfigurationProof, record expected: CodexPersistentServerRecord,
    ) throws -> Bool {
        try requireCoordinationRecord(expected, profileHash: proof.profileHash).coordinationConfiguration == proof
    }

    func invalidateCoordinationConfiguration(record expected: CodexPersistentServerRecord) throws {
        var current = try requireCoordinationRecord(expected)
        guard current.coordinationConfiguration != nil else { return }
        current.coordinationConfiguration = nil
        try CodexPrivateRuntimeFile.replace(JSONEncoder().encode(current), at: recordURL)
    }

    private func requireCoordinationRecord(
        _ expected: CodexPersistentServerRecord, profileHash: String? = nil,
    ) throws -> CodexPersistentServerRecord {
        guard let current = try record(), current.identity == expected.identity,
              current.url == expected.url, current.runtimeIdentifier == expected.runtimeIdentifier,
              CodexManagedProcessIdentity.capture(current.identity.pid) == current.identity
        else { throw CodexManagedServerError.unavailable }
        if let profileHash {
            guard try CodexPrivateRuntimeFile.read(configurationURL) == Data(profileHash.utf8)
            else { throw CodexManagedServerError.unavailable }
        }
        return current
    }
}
