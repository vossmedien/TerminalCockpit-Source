import CoreDomain
import Foundation

/// The tile as the channel first saw it: binding, permissions and history account.
struct NativeChannelAuthority {
    let binding: SessionGoalBinding
    let permissions: SessionPermissionConfiguration
    let historyAccountID: AccountID

    init(_ session: WorkspaceSession) {
        binding = SessionGoalBinding(session)
        permissions = session.permissions
        historyAccountID = session.effectiveHistoryAccountID
    }

    func matches(_ session: WorkspaceSession) -> Bool {
        binding.matches(session) && session.permissions == permissions
            && session.effectiveHistoryAccountID == historyAccountID
    }
}

@MainActor
enum NativeChannelDeclines {
    struct Decline {
        let at: Date
        let session: SessionID
        var headTried = false
    }

    static let lasts: TimeInterval = 60
    static var declines = [String: Decline]()

    static func decline(_ intentID: String, session: SessionID, now: Date = Date()) -> NativeChannelOutcome {
        declines[intentID] = Decline(at: now, session: session)
        return .typed
    }

    static func current(now: Date = Date()) -> Set<String> {
        declines = declines.filter { !$0.value.headTried || now.timeIntervalSince($0.value.at) < lasts }
        return Set(declines.keys)
    }

    /// A delivery pass tries `entry`; when it is the queue's head, the session's earlier declines may lapse.
    static func tries(_ entry: CockpitQueuedInput, queue: [CockpitQueuedInput], session: SessionID) {
        if entry.id == queue.first?.id {
            headTried(session)
        }
    }

    /// The session's queue head was tried: its earlier declines may lapse.
    static func headTried(_ session: SessionID) {
        for (id, decline) in declines where decline.session == session {
            declines[id]?.headTried = true
        }
    }

    static func clear(_ intentID: String) {
        declines[intentID] = nil
    }
}
