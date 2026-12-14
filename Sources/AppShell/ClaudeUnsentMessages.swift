import CoreDomain
import Foundation

/// The Cockpit's last message per session that may still sit unsent in Claude's input box.
@MainActor
enum ClaudeUnsentMessages {
    static var pending: [SessionID: String] = [:]
    static var processes: [SessionID: Int32] = [:]
    /// What the Cockpit itself pasted, into which process, at which manual-input generation; a matching
    /// draft the user left or edited since is never its own.
    struct OwnPaste {
        let text: String
        let process: Int32?
        let generation: UInt64?
    }

    static var ownPastes: [SessionID: OwnPaste] = [:]

    static func clear(_ id: SessionID) {
        pending[id] = nil
        processes[id] = nil
    }
}

/// TC#183: `pending` is the Cockpit's own paste (note, answer, continuation), never the user's text. The
/// typed delivery (`confirm` in `CockpitClaudeSupervision`) clears it only on its success path; a delivery
/// that throws after its Return went in (the tile started working, the CLI ended, the attempts ran out)
/// left the entry for good. Every reader took it for an unsent message: ten reported workers kept CLI and
/// tile on 3.12.2026 with "ungesendete Nachricht" although nobody had typed there. An entry counts only
/// while its message can still stand in that process's input line; the user's own draft is held by the
/// screen checks (`draft in input`, `ClaudeInputBox.draft`) and is never touched here.
extension ClaudeUnsentMessages {
    enum Standing: Equatable {
        /// The input line may still hold the message, or nothing proves otherwise.
        case unsent
        /// Proven gone: another process, no running CLI, or a visibly empty input line.
        case delivered
    }

    /// `process`: the CLI the message went to; `current`: the running CLI's PID, nil when unknown (a remote
    /// attach runs without one); `running`: whether any CLI runs in the tile.
    static func standing(
        recordedProcess process: Int32?, running: Bool, currentProcess current: Int32?, inputScreen: String,
        delivering: Bool,
    ) -> Standing {
        // A delivery under the typing lock may not have rendered its paste yet.
        guard !delivering else { return .unsent }
        guard running else { return .delivered }
        if let process, let current, process != current {
            return .delivered
        }
        // Only a visibly empty input line proves it: during a running turn Claude keeps a paste in the box.
        let showsInputLine = inputScreen.components(separatedBy: .newlines).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("❯") || line.hasPrefix("›")
        }
        return showsInputLine && ClaudeInputBox.draft(in: inputScreen) == nil ? .delivered : .unsent
    }

    /// Whether a pending entry still holds this session; a delivered one is dropped on the way, so every
    /// other reader (tile closure, sleep, archive) stops counting it too. Also clears the backlog an
    /// earlier build left behind, on the first housekeeping pass that reads it. An unproven one holds for
    /// `holdLimit` from the first pass that found it, then no longer; the entry itself stays for the
    /// readers that tell the Cockpit's paste from the user's draft.
    @discardableResult
    static func holds(
        _ id: SessionID, running: Bool, currentProcess: Int32?, inputScreen: String, delivering: Bool,
        now: Date = Date(),
    ) -> Bool {
        holdDeadline(
            id, running: running, currentProcess: currentProcess, inputScreen: inputScreen, delivering: delivering,
            now: now,
        ).map { now < $0 } ?? false
    }

    /// Until when the unproven entry holds; nil when there is none or it was proven delivered.
    static func holdDeadline(
        _ id: SessionID, running: Bool, currentProcess: Int32?, inputScreen: String, delivering: Bool, now: Date,
    ) -> Date? {
        guard let text = pending[id] else {
            held[id] = nil
            return nil
        }
        let standing = standing(
            recordedProcess: processes[id], running: running, currentProcess: currentProcess,
            inputScreen: inputScreen, delivering: delivering,
        )
        guard standing == .unsent else {
            drop(id)
            return nil
        }
        var entry = held[id].flatMap { $0.text == text && $0.process == processes[id] ? $0 : nil }
            ?? Held(text: text, process: processes[id], since: now)
        let deadline = entry.since.addingTimeInterval(holdLimit)
        if now >= deadline, !entry.expiryLogged {
            entry.expiryLogged = true
            CockpitOrchestrationLog.logger.notice("""
            unsent message of \(id.rawValue.uuidString, privacy: .public) no longer holds: unproven since \(
                entry.since.ISO8601Format(),
                privacy: .public,
            )
            """)
        }
        held[id] = entry
        return deadline
    }

    private static func drop(_ id: SessionID) {
        pending[id] = nil
        processes[id] = nil
        ownPastes[id] = nil
        held[id] = nil
        CockpitOrchestrationLog.logger.notice("""
        unsent message of \(id.rawValue.uuidString, privacy: .public) dropped: delivered or its process ended
        """)
    }

    /// TC#183 (Nachtrag 3.12.2026): a screen without a readable input line or with a folded paste proves
    /// neither way, and held d42ff90d and 38a9ca29 for hours as "ungesendete Nachricht". Like an unresolved
    /// delivery (`CockpitFinishedWorkerClosure.settledDelivery`) it holds a quarter of an hour, no longer.
    static let holdLimit: TimeInterval = 15 * 60

    struct Held: Equatable {
        let text: String
        let process: Int32?
        let since: Date
        var expiryLogged = false
    }

    /// When each unproven entry was first found unsent; a new text or process starts a new limit.
    static var held: [SessionID: Held] = [:]

    /// TC#183: text in the input line is the user's draft unless it is the Cockpit's own message, still
    /// pending, pasted into that CLI at a manual-input generation that has not moved since, and standing
    /// there alone (whole or folded). Anything else, a key or a dropped file path beside it included,
    /// is the user's and keeps the tile.
    static func isUserDraft(_ id: SessionID, inputScreen: String, process: Int32?, generation: UInt64?) -> Bool {
        guard let draft = ClaudeInputBox.draft(in: inputScreen) else { return false }
        guard let own = ownPastes[id], pending[id] == own.text, let pasted = own.generation, let generation,
              own.process == process, generation == pasted else { return true }
        return !ClaudeInputBox.holdsOnly(own.text, in: inputScreen)
            && !NativeInstructionOwnPasteProof.isClaudePasteMarker(draft, for: own.text)
    }
}

@MainActor
extension CockpitReleasedWorkers {
    /// The Cockpit's own message still waiting in the tile's input line.
    static func unsentMessageHold(
        _ id: SessionID, running: Bool = true, currentProcess: Int32?, inputScreen: String, delivering: Bool,
        now: Date = Date(),
    ) -> String? {
        guard let deadline = ClaudeUnsentMessages.holdDeadline(
            id, running: running, currentProcess: currentProcess, inputScreen: inputScreen, delivering: delivering,
            now: now,
        ), now < deadline else { return nil }
        return "ungesendete Nachricht, Frist bis \(deadline.formatted(date: .omitted, time: .shortened))"
    }
}

extension CockpitRootView {
    /// Each housekeeping pass drops the Cockpit's own messages proven delivered (or whose CLI ended), so
    /// no reader (release, tile closure, sleep, archive) counts them; the first pass clears the backlog.
    func dropDeliveredUnsentMessages() {
        for id in Array(ClaudeUnsentMessages.pending.keys) {
            _ = unsentMessageHold(id)
        }
        ClaudeUnsentMessages.held = ClaudeUnsentMessages.held.filter { ClaudeUnsentMessages.pending[$0.key] != nil }
    }

    func unsentMessageHold(_ id: SessionID, now: Date = Date()) -> String? {
        let lifecycle = runtimeStore.runtime(for: id)?.lifecycle
        return CockpitReleasedWorkers.unsentMessageHold(
            id, running: lifecycle?.isRunning == true, currentProcess: lifecycle?.processIdentifier,
            inputScreen: lifecycle?.liveInputScreenText ?? "", delivering: CockpitTypingLock.isHeld(id), now: now,
        )
    }

    /// TC#183: unsent input that holds a worker's tile: the user's own draft, else the Cockpit's message
    /// within its limit. The Cockpit's untouched paste is no draft of the user's.
    func workerInputHold(_ id: SessionID, now: Date = Date()) -> String? {
        let lifecycle = runtimeStore.runtime(for: id)?.lifecycle
        if ClaudeUnsentMessages.isUserDraft(
            id, inputScreen: lifecycle?.liveInputScreenText ?? "", process: lifecycle?.processIdentifier,
            generation: lifecycle?.userInputGeneration,
        ) {
            return "ungesendete Eingabe in der Kachel"
        }
        return unsentMessageHold(id, now: now)
    }
}
