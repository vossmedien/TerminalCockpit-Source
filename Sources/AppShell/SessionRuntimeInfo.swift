import ClaudeCLIAdapter
import CoreDomain
import Foundation
import Observation
import SessionFeature
import UsageFeature

/// What a session runs: its model, effort, Fast mode and, for Claude, ultracode. Read from the
/// running CLI where it tells (Claude's status line, Codex's rollout), else from the session's
/// own launch settings.
struct SessionRuntimeInfo: Equatable {
    var model: String
    var effort: String?
    /// The existing configured choice, or the native value when confirmed.
    var fast = false
    /// Native Fast confirmation, independent of model/effort and configured intent.
    var confirmedFast: Bool?
    var ultracode = false
    /// Read from the running CLI rather than the stored launch settings.
    var isLive = false

    /// "Opus 5.5 · high · Fast · ultracode"
    var label: String {
        ([model] + details).joined(separator: " · ")
    }

    /// "high · Fast · ultracode", nil without any; for places that show the model on its own line.
    var detail: String? {
        details.isEmpty ? nil : details.joined(separator: " · ")
    }

    private var details: [String] {
        var parts: [String] = []
        if let effort, !effort.isEmpty {
            parts.append(effort)
        }
        if confirmedFast == true {
            parts.append(String(localized: "Fast", bundle: .main))
        }
        if ultracode {
            parts.append("ultracode")
        }
        return parts
    }
}

/// One observable value per session; updating a peer cannot invalidate this entry's readers.
@MainActor
@Observable
final class SessionRuntimeInfoEntry {
    private(set) var info: SessionRuntimeInfo?

    func update(_ next: SessionRuntimeInfo?) {
        guard next != info else { return }
        info = next
    }
}

/// Stable entries let each tile and project row observe only its own runtime information.
@MainActor
final class SessionRuntimeMonitor {
    static let shared = SessionRuntimeMonitor()
    private var entries: [SessionID: SessionRuntimeInfoEntry] = [:]

    func entry(for sessionID: SessionID) -> SessionRuntimeInfoEntry {
        if let entry = entries[sessionID] {
            return entry
        }
        let entry = SessionRuntimeInfoEntry()
        entries[sessionID] = entry
        return entry
    }

    func info(for sessionID: SessionID) -> SessionRuntimeInfo? {
        entry(for: sessionID).info
    }

    func infos(for sessionIDs: [SessionID]) -> [SessionID: SessionRuntimeInfo] {
        var result: [SessionID: SessionRuntimeInfo] = [:]
        for sessionID in sessionIDs {
            if let info = entry(for: sessionID).info {
                result[sessionID] = info
            }
        }
        return result
    }

    func update(_ next: [SessionID: SessionRuntimeInfo]) {
        for (sessionID, info) in next {
            entry(for: sessionID).update(info)
        }
        for (sessionID, entry) in entries where next[sessionID] == nil {
            entry.update(nil)
        }
    }
}

extension CockpitRootView {
    func refreshSessionRuntimes() async {
        var next: [SessionID: SessionRuntimeInfo] = [:]
        next.reserveCapacity(workspaceSessions.count)
        for session in workspaceSessions {
            if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
                next[session.id] = await runtimeInfo(for: session)
            } else {
                next[session.id] = storedRuntimeInfo(for: session)
            }
        }
        SessionRuntimeMonitor.shared.update(next)
    }

    private func runtimeInfo(for session: WorkspaceSession) async -> SessionRuntimeInfo {
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        var info = storedRuntimeInfo(for: session)
        switch session.provider {
        case .claude:
            guard let live = await Task.detached(priority: .utility, operation: {
                ClaudeUsageBridge.tileRuntime(forTile: session.id.rawValue)
            }).value else { return info }
            info = SessionRuntimeInfo(
                model: live.modelName, effort: live.effort, fast: live.fastMode,
                confirmedFast: live.fastMode, ultracode: info.ultracode,
                isLive: true,
            )
            // Ultracode is not in the status line; a drawn tile shows it on its input box.
            if lifecycle?.showsLiveScreen == true, lifecycle?.liveScreenText.contains(" ultracode ─") == true {
                info.ultracode = true
            }
            return info
        case .openCode, .antigravity:
            return info
        default:
            return await codexRuntimeInfo(for: session, fallback: info)
        }
    }

    private func storedRuntimeInfo(for session: WorkspaceSession) -> SessionRuntimeInfo {
        var effort = ["Standard", ""].contains(session.reasoning) ? nil : session.reasoning
        let model: String = switch session.provider {
        case .claude:
            ClaudeSessionSupport.title(for: session.model)
        case .antigravity:
            AntigravitySessionSupport.title(for: session.model)
        default:
            modelTitle(session.model, accountID: session.accountID)
        }
        var info = SessionRuntimeInfo(model: model, effort: effort)
        if session.isClaudeSession {
            let tile = session.id.rawValue.uuidString
            info.ultracode = SessionSpeedStore.isOn(.ultracode, for: tile) || session.reasoning == "ultracode"
            info.fast = SessionSpeedStore.isOn(.fast, for: tile)
            if effort == "ultracode" {
                effort = nil
                info.effort = nil
            }
        }
        return info
    }

    /// The catalog's name for a model ("GPT-6 Sol"), else its ID.
    func modelTitle(_ model: String, accountID: AccountID) -> String {
        RuntimeProviderCatalog.models(from: modelCatalogController.state(for: accountID))
            .first { $0.id == model }?.title ?? model
    }
}
