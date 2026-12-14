import CodexRuntime
import CoreDomain
import Foundation
import TerminalHostProtocol
import TerminalHostRuntimeAdapter
import TerminalSwiftTermAdapter

extension CockpitResourceComposition {
    /// Reserves one host-owned app-server open. The returned operation is consumed only by the
    /// persistent runtime's new-process path; reattachment never obtains a reservation.
    func persistentHostStartAdmission(
        accountID: AccountID, binding: String, original: CockpitNativeStartBinding,
        projectID: ProjectID?, validateBinding: @MainActor @escaping () throws -> Void,
    ) async throws -> CodexPersistentHostStartAdmission {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try CockpitAccountWorkReserve.shared.requireWork(accountID)
        try validateBinding()
        try await prepareManagementHost()
        let revalidate: @MainActor @Sendable () throws -> Void = {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitAccountWorkReserve.shared.requireWork(accountID)
            try validateBinding()
        }
        if await hostLacksAdmission() {
            try revalidate()
            return { request in try await Self.openPersistentHost(request, ticket: nil) }
        }
        let reservation = try await reserveStart(
            accountID: accountID, sessionID: original.sessionID, projectID: projectID, scope: original.scope,
            binding: "backend/" + binding,
            userInitiated: original.sessionID.map(manualStarts.contains) == true,
            validate: { try revalidate() },
        )
        guard let cancellation = startCancellations[reservation.ticket.request.requestID] else {
            throw CockpitResourceControlError.startUnconfirmed
        }
        return { request in
            var attempted = false
            defer {
                let finalAttempted = attempted
                Task { @MainActor in
                    await self.settleTerminalStart(
                        .init(kind: .hosted, reservation: reservation), attempted: finalAttempted,
                    )
                }
            }
            try await MainActor.run {
                try cancellation.validate()
                try revalidate()
            }
            attempted = true
            return try await Self.openPersistentHost(request, ticket: reservation.ticket)
        }
    }

    /// The first component is the account carried by the original native binding.
    nonisolated static func persistentHostStartAccountID(binding: String) throws -> AccountID {
        guard let rawValue = binding.split(separator: "/", maxSplits: 1).first,
              let id = UUID(uuidString: String(rawValue)) else {
            throw CockpitResourceControlError.bindingChanged
        }
        return AccountID(rawValue: id)
    }

    private nonisolated static func openPersistentHost(
        _ request: CodexServerProcessLaunch, ticket: HostStartTicket?,
    ) async throws -> CodexServerProcessLease {
        try await Task.detached(priority: .utility) {
            guard let client = TerminalHostClient.bundled() else { throw HostClientError.unavailable }
            let result = try client.open(
                key: request.key, executable: request.executable.path, arguments: request.arguments,
                environment: request.environment.map { "\($0.key)=\($0.value)" },
                directory: request.directory.path, size: (120, 40), orphanGrace: request.orphanGrace,
                startTicket: ticket,
            )
            let subscription = try HostOutputSubscription.connect(
                paths: client.paths, key: request.key, processIdentifier: result.processIdentifier,
            )
            return CodexServerProcessLease(
                processIdentifier: result.processIdentifier, reattached: result.reattached,
                output: subscription.output, detach: { subscription.detach() },
            )
        }.value
    }
}
