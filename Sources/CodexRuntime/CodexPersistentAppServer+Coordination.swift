import Foundation

extension CodexPersistentAppServer {
    func recordCoordinationConfiguration(
        configuration: Data, accountID: String, sessionID: String, threadID: String,
        workingDirectory: URL, runtimeIdentifier: String,
    ) async throws {
        let (store, record, profileHash) = try await coordinationRecord(runtimeIdentifier: runtimeIdentifier)
        let proof = try coordinationProof(
            configuration: configuration, accountID: accountID, sessionID: sessionID, threadID: threadID,
            workingDirectory: workingDirectory, profileHash: profileHash,
        )
        try store.recordCoordinationConfiguration(proof, record: record)
    }

    func confirmsCoordinationConfiguration(
        configuration: Data, accountID: String, sessionID: String, threadID: String,
        workingDirectory: URL, runtimeIdentifier: String,
    ) async throws -> Bool {
        let (store, record, profileHash) = try await coordinationRecord(runtimeIdentifier: runtimeIdentifier)
        let proof = try coordinationProof(
            configuration: configuration, accountID: accountID, sessionID: sessionID, threadID: threadID,
            workingDirectory: workingDirectory, profileHash: profileHash,
        )
        return try store.confirmsCoordinationConfiguration(proof, record: record)
    }

    func invalidateCoordinationConfiguration(runtimeIdentifier: String) async throws {
        let (store, record, _) = try await coordinationRecord(runtimeIdentifier: runtimeIdentifier)
        try store.invalidateCoordinationConfiguration(record: record)
    }

    private func coordinationRecord(
        runtimeIdentifier: String,
    ) async throws -> (CodexPersistentServerStore, CodexPersistentServerRecord, String) {
        let expected = generation
        guard !stopping, !detaching, pending == nil, controller != nil, let store, let identity,
              let connection, connection.runtimeIdentifier == runtimeIdentifier,
              let record = try store.record(), record.identity == identity,
              record.url == connection.url, record.runtimeIdentifier == runtimeIdentifier
        else { throw CodexManagedServerError.unavailable }
        let hostPID = try await host.processIdentifier(for: store.key)
        guard generation == expected, !stopping, !detaching, controller != nil,
              self.connection?.runtimeIdentifier == runtimeIdentifier, self.identity == identity,
              hostPID == identity.pid, CodexManagedProcessIdentity.capture(identity.pid) == identity
        else { throw CodexManagedServerError.unavailable }
        let executable = URL(fileURLWithPath: identity.executable)
        let retained = try store.retainedLaunchProfile(executable: executable, requested: profile)
        let profileHash = try CodexPersistentServerStore.configuration(
            executable: executable,
            profile: retained.profile,
        )
        return (store, record, profileHash)
    }

    private func coordinationProof(
        configuration: Data, accountID: String, sessionID: String, threadID: String,
        workingDirectory: URL, profileHash: String,
    ) throws -> CodexCoordinationConfigurationProof {
        guard scope == accountID + "/" + sessionID, !threadID.isEmpty,
              workingDirectory.isFileURL, workingDirectory.path.hasPrefix("/")
        else { throw CodexManagedServerError.unavailable }
        return try CodexCoordinationConfigurationProof(
            accountID: accountID, sessionID: sessionID, threadID: threadID,
            workingDirectory: workingDirectory.standardizedFileURL.resolvingSymlinksInPath().path,
            configurationHash: CodexConfigurationJSON.digest(configuration), profileHash: profileHash,
        )
    }
}
