import AccountFeature
import CodexAppServerAdapter
import Foundation

public extension LiveAccountRuntimeManager {
    /// After a Codex update: every account app-server on another build moves to `executable`, one
    /// still connecting on a later call. Counts compare each server's own build, not a guess.
    func moveAppServers(to executable: URL) async -> AppServerMoveCount {
        executableURL = executable
        var count = AppServerMoveCount()
        for source in Array(sources.values) + Array(historySources.values) {
            switch await source.move(to: executable) {
            case .unchanged: break
            case .moved: count.moved += 1
            case .busy: count.busy += 1
            }
        }
        return count
    }
}
