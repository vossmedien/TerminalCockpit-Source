import CoreDomain
import Foundation
import PersistenceAPI

public extension SQLiteAppPersistence {
    func updateAccountWorkReserve(
        id: AccountID, remainingPercent: Int?, updatedAt: Date,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedAccountProfile {
        try updateAccountWorkReserve(
            id: id, remainingPercent: remainingPercent, updatedAt: updatedAt, schedule: nil, authorize: authorize,
        )
    }

    func updateAccountWorkReserve(
        id: AccountID, remainingPercent: Int?, updatedAt: Date, schedule: AccountReserveScheduleGrant,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedAccountProfile {
        try updateAccountWorkReserve(
            id: id, remainingPercent: remainingPercent, updatedAt: updatedAt,
            schedule: Optional(schedule), authorize: authorize,
        )
    }
}

private extension SQLiteAppPersistence {
    func updateAccountWorkReserve(
        id: AccountID, remainingPercent: Int?, updatedAt: Date, schedule: AccountReserveScheduleGrant?,
        authorize: @escaping @Sendable () throws -> Void,
    ) throws -> PersistedAccountProfile {
        guard remainingPercent.map({ (0 ... 100).contains($0) }) ?? true else {
            throw AccountReservePersistenceError.invalidPercentage
        }
        try Task.checkCancellation()
        try authorize()
        return try connection.transaction {
            let store = AccountProfileStore(connection: connection)
            guard var current = try store.load().first(where: { $0.id == id }) else {
                throw AccountReservePersistenceError.profileNotFound
            }
            current.workReservePercent = remainingPercent
            current.updatedAt = updatedAt
            try Task.checkCancellation()
            try authorize()
            if let schedule {
                try ScheduledRunStore(connection: connection).requireAccountReserveGrant(schedule, now: Date())
            }
            try store.upsert(current)
            return current
        }
    }
}
