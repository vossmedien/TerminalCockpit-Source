import CoreDomain
import Foundation
import Observation

struct SubagentViewerTarget: Identifiable, Equatable {
    let sessionID: SessionID
    let child: OrchestrationSubagentSnapshot
    /// A background shell, monitor or Claude subagent as it was when opened.
    var item: SessionBackgroundWork.Item?

    var id: String {
        child.threadID
    }
}

/// Opens the live transcript of one native subagent, or a shell's output, from anywhere it is listed.
@MainActor
@Observable
final class SubagentViewerPresenter {
    var target: SubagentViewerTarget?

    func open(sessionID: SessionID, child: OrchestrationSubagentSnapshot, item: SessionBackgroundWork.Item? = nil) {
        target = .init(sessionID: sessionID, child: child, item: item)
    }

    func open(sessionID: SessionID, item: SessionBackgroundWork.Item) {
        open(sessionID: sessionID, child: .init(item: item), item: item)
    }
}
