import AccountFeature
import CodexAPI
import CodexRuntime
import CoreDomain
import Foundation

public extension LiveAccountRuntimeManager {
    func runSystemCheck(id: AccountID) async throws -> CodexDoctorReport {
        guard !systemCheckBlockedAccountIDs.contains(id) else {
            throw CodexDoctorFailure.profileUnavailable
        }
        await cancelAndAwaitSystemCheck(for: id)
        try Task.checkCancellation()
        guard !systemCheckBlockedAccountIDs.contains(id), let profile = profiles[id] else {
            throw CodexDoctorFailure.profileUnavailable
        }
        let runner = CodexDoctorRunner(
            executableURL: executableURL,
            profile: runtimeProfile(for: profile.location),
        )
        let token = UUID()
        let task = Task { try await runner.run() }
        systemCheckFlights[id] = AccountSystemCheckFlight(token: token, task: task)
        do {
            let report = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            clearSystemCheckFlight(for: id, token: token)
            return report
        } catch {
            clearSystemCheckFlight(for: id, token: token)
            throw error
        }
    }
}

extension LiveAccountRuntimeManager {
    func cancelAndAwaitSystemCheck(for id: AccountID) async {
        while let flight = systemCheckFlights[id] {
            flight.task.cancel()
            _ = try? await flight.task.value
            if systemCheckFlights[id]?.token == flight.token {
                systemCheckFlights[id] = nil
            }
        }
    }

    func clearSystemCheckFlight(for id: AccountID, token: UUID) {
        guard systemCheckFlights[id]?.token == token else { return }
        systemCheckFlights[id] = nil
    }

    func runtimeProfile(for location: AccountProfileLocation) -> CodexRuntimeProfile {
        CodexRuntimeProfile(
            homeDirectory: location.codexHome,
            sqliteDirectory: location.codexHome,
            logDirectory: location.logs,
            homeOwnership: location.homeKind == .existingLocal ? .existingLocal : .managed,
        )
    }
}

struct AccountSystemCheckFlight: Sendable {
    let token: UUID
    let task: Task<CodexDoctorReport, Error>
}
