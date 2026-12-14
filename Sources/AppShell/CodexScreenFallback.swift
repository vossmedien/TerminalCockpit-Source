import CoreDomain
import Foundation
import ReleaseChannelFeature
import SessionFeature

enum CodexScreenFallback: Equatable {
    case waiting(String)
    case busy
    case none
}

extension CodexScreenActivity {
    /// The live screen fallback for one tile, given the merged rule catalog's match for its provider.
    func fallback(
        for screen: Screen, session: SessionID, match: ScreenStateMatch, now: Date = Date(),
    ) -> CodexScreenFallback {
        if let question = screen.inputQuestion {
            return .waiting(question)
        }
        if match.state == .blocked {
            return .waiting(match.rule)
        }
        // A local override that calls this screen idle suppresses both the hint and the hold.
        if match.source != .bundled, match.state == .idle {
            return .none
        }
        // Also on a screen without the hint: the working hold bridges a transient redraw. A hint on
        // an unchanged screen past its limit stays rejected; the catalog does not revive it.
        let working = isWorking(session, projection: screen, now: now)
        if screen.working || working {
            return working ? .busy : .none
        }
        return match.state == .working ? .busy : .none
    }
}

extension CockpitRootView {
    /// The merged rule catalog is a fallback only where no native report exists. A valid local
    /// override must change this live fallback, not only the "Warum dieser Status?" explanation.
    func codexScreenFallback(
        for screen: CodexScreenActivity.Screen, session: SessionID,
    ) -> CodexScreenFallback {
        let match = ScreenStateRuleStore.shared.classify(
            screen.text, agent: screen.isOpenCode ? "opencode" : "codex",
        )
        return CodexScreenActivity.shared.fallback(for: screen, session: session, match: match)
    }
}
