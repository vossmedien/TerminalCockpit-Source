import AccountFeature
import Foundation

extension AccountManagementController {
    func moveAppServers(to executable: URL) async -> AppServerMoveCount {
        await manager?.moveAppServers(to: executable) ?? AppServerMoveCount()
    }
}
