import AccountFeature
import CoreDomain
import Foundation

extension AccountManagementController {
    func setWorkReserve(
        id: AccountID, remainingPercent: Int?, schedule: AccountReserveScheduleGrant? = nil,
        authorize: (@Sendable () throws -> Void)? = nil,
    ) async -> Bool {
        await perform {
            guard let manager else { throw AccountUIError.unavailable }
            if let schedule {
                guard let authorize else { throw AccountUIError.unavailable }
                try await manager.setWorkReserve(
                    id: id, remainingPercent: remainingPercent, schedule: schedule, authorize: authorize,
                )
            } else if let authorize {
                try await manager.setWorkReserve(id: id, remainingPercent: remainingPercent, authorize: authorize)
            } else {
                try await manager.setWorkReserve(id: id, remainingPercent: remainingPercent)
            }
            notice = String(localized: "Arbeitsreserve wurde aktualisiert.", bundle: .main)
        }
    }
}
