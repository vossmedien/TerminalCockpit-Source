import Foundation

extension CompanionSync {
    func isMacOnline(now: Date = Date()) -> Bool {
        heartbeat.map { !$0.isStale(now: now) } ?? false
    }

    /// A stale heartbeat may mean iOS deferred background refresh, not that the Mac went away.
    /// Interactive commands refresh the bound CloudKit view once before deciding whether to send.
    func refreshConnectionIfNeeded() async -> Bool {
        guard !isMacOnline() else { return true }
        await refresh()
        return isMacOnline()
    }
}
