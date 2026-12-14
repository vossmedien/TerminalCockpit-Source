import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

/// Exact native workspace identity, independent of email and the physical profile home.
enum CodexOrchestrationAccountIdentity {
    /// A closed transport may reconnect, but the replacement must pass the native account gate.
    /// Timeouts, malformed responses and authentication failures never authorize that recovery.
    static func isDisconnected(_ error: Error) -> Bool {
        guard let error = error as? CodexAppServerError else { return false }
        switch error {
        case .transportClosed, .notInitialized, .webSocketConnectionFailed: return true
        default: return false
        }
    }

    static func validate(expectedProviderAccountID: String?, account: AccountReadResult) throws {
        guard let expectedProviderAccountID else { return }
        guard !expectedProviderAccountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              account.requiresOpenaiAuth, account.account?.type == "chatgpt",
              account.workspaceRouting?.chatgptAccountId == expectedProviderAccountID
        else { throw OrchestrationError.permissionChanged }
    }
}

extension CodexOrchestrationRuntime {
    /// A configured native identity replaces the existing model-list health read.
    /// Identity failures throw. Only a disconnected transport follows the existing reconnect path.
    static func isHealthy(_ client: CodexAppServerClient, profile: CodexOrchestrationProfile) async throws -> Bool {
        if profile.expectedProviderAccountID != nil {
            do {
                try await verifyAccount(client, expectedProviderAccountID: profile.expectedProviderAccountID)
                return true
            } catch where CodexOrchestrationAccountIdentity.isDisconnected(error) {
                return false
            }
        }
        do {
            _ = try await client.listModels(limit: 1, includeHidden: false)
            return true
        } catch { return false }
    }

    static func verifyAccount(_ client: CodexAppServerClient, expectedProviderAccountID: String?) async throws {
        guard let expectedProviderAccountID else { return }
        guard !expectedProviderAccountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OrchestrationError.permissionChanged
        }
        do {
            let account = try await client.readAccount(refreshToken: false)
            try Task.checkCancellation()
            try CodexOrchestrationAccountIdentity.validate(
                expectedProviderAccountID: expectedProviderAccountID, account: account,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch where CodexOrchestrationAccountIdentity.isDisconnected(error) {
            throw error
        } catch {
            throw OrchestrationError.permissionChanged
        }
    }

    func revalidateStartupProfile(
        _ startup: OrchestrationConnectionStartup, seed: OrchestrationConnectionSeed, accountID: AccountID,
    ) async throws {
        do {
            try await revalidateProfile(startup.profile, accountID: accountID, generation: startup.generation)
        } catch {
            if startups[accountID]?.id == startup.id {
                startups[accountID] = nil
                // Only this uninstalled remote client is ours to close. Auth failure never
                // releases/stops the native server, which can still own existing goals.
                if connections[accountID]?.client !== seed.client {
                    _ = await seed.client.stop()
                }
            }
            throw error
        }
    }

    /// Root calls this immediately before the attachment resume, after reading its thread.
    /// This is a mutation-boundary read, never an additional periodic health poll.
    func validateAccountForResume(_ connection: OrchestrationConnection, accountID: AccountID) async throws {
        let generation = lifecycleGeneration
        guard !isShutDown, connections[accountID]?.client === connection.client else {
            throw CancellationError()
        }
        try await Self.verifyAccount(
            connection.client, expectedProviderAccountID: connection.profile.expectedProviderAccountID,
        )
        try await revalidateProfile(connection.profile, accountID: accountID, generation: generation)
        guard connections[accountID]?.client === connection.client else { throw CancellationError() }
    }

    /// Recheck current manager policy after native/seed awaits, before publishing the client.
    /// No native request here: this remains the existing account-scoped profile port.
    func revalidateProfile(
        _ profile: CodexOrchestrationProfile, accountID: AccountID, generation: UInt64,
    ) async throws {
        guard !isShutDown, generation == lifecycleGeneration else { throw CancellationError() }
        let current = try await validatedProfile(accountID)
        try Task.checkCancellation()
        guard !isShutDown, generation == lifecycleGeneration else { throw CancellationError() }
        guard current == profile else { throw OrchestrationError.permissionChanged }
    }
}
