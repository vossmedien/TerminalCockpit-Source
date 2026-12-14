import AccountFeature
import CoreDomain

public extension LiveAccountRuntimeManager {
    func setWorkReserve(
        id: AccountID, remainingPercent: Int?, schedule: AccountReserveScheduleGrant,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws {
        try authorize()
        guard profiles[id] != nil else { throw LiveAccountRuntimeError.profileUnavailable }
        let stored = try await registry.setWorkReserve(
            id: id, remainingPercent: remainingPercent, schedule: schedule, authorize: authorize,
        )
        guard var current = profiles[id] else { throw LiveAccountRuntimeError.profileUnavailable }
        current.workReservePercent = stored.workReservePercent
        profiles[id] = current
    }

    func setWorkReserve(
        id: AccountID, remainingPercent: Int?, authorize: @escaping @Sendable () throws -> Void,
    ) async throws {
        try authorize()
        guard profiles[id] != nil else { throw LiveAccountRuntimeError.profileUnavailable }
        let stored = try await registry.setWorkReserve(
            id: id, remainingPercent: remainingPercent, authorize: authorize,
        )
        // Publishing the committed value must not resurrect a concurrently removed profile.
        guard var current = profiles[id] else { throw LiveAccountRuntimeError.profileUnavailable }
        current.workReservePercent = stored.workReservePercent
        profiles[id] = current
    }
}
