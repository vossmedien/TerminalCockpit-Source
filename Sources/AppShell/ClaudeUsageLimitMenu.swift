import CoreDomain
import Foundation
import SessionFeature

/// Claude Code's usage-limit menu, read at its option rows:
///
///     What do you want to do?
///     ❯ 1. Stop and wait for limit to reset
///       2. Wait here, then continue automatically at 2am
///       3. Switch to usage credits
///
/// It is no question of the user's project. Option 1 ends the automatic continuation, option 3 costs
/// money; neither is ever chosen for the user, and no API answers the menu. After the limit reset the
/// Cockpit chooses option "Wait here, then continue automatically …" by that exact label only.
/// The menu stays on screen after the reset, when `isUsageLimited` no longer holds, so its rows decide,
/// not the transcript (C8035840 and D6604AE9 on 21.11.2026 asked the user from 02:00 on).
enum ClaudeUsageLimitMenu {
    static let stopLabel = "Stop and wait for limit to reset"
    static let waitLabel = "Wait here, then continue automatically"
    /// A reset named in whole minutes ("at 2am") has passed once this much later.
    static let resetGrace: TimeInterval = 60
    /// One press, then the screen has to change; another press only after this long.
    static let pressInterval: TimeInterval = 90
    /// A reset counts as passed only this long: the menu stands at most five hours before its reset,
    /// so yesterday's "2am" is no proof at 1am, and a reset kept from an earlier limit expires.
    static let resetWindow: TimeInterval = 12 * 3600
    /// Sent over the tile's native peer channel once the post-reset `--resume` relaunch is ready.
    static let continuationMessage =
        "Das Nutzungslimit wurde zurückgesetzt und die Sitzung wurde neu verbunden. "
            + "Bitte mach dort weiter, wo du vor dem Limit aufgehört hast."

    /// Guard for relaunching a tile past its limit reset without ever pressing a menu key
    /// (option 3 switches to paid usage credits).
    static func mayRelaunchAfterReset(
        running: Bool, typedRecently: Bool, mayPress: Bool, inFlight: Bool,
        scopeStopped: Bool, hasWorkPermit: Bool, reserveBlocked: Bool, failures: Int = 0,
    ) -> Bool {
        running && !typedRecently && mayPress && !inFlight && !scopeStopped && hasWorkPermit && !reserveBlocked
            && failures < maximumRelaunchFailures
    }

    /// A relaunch restarts the process: after this many failures in a row the menu waits for the user.
    static let maximumRelaunchFailures = 3

    /// The menu's live list on a tile's screen; a quoted option row in prose or scrollback is none.
    static func isShown(on screen: String) -> Bool {
        isMenu(choices: TerminalChoiceParser.choices(in: screen).map(\.plainLabel))
    }

    /// The menu from a question's text and its option labels, as an answer path sees it.
    /// A question's text counts only with both rows, stop and wait: one numbered line in prose is none.
    static func isMenu(prompt: String = "", choices: [String] = []) -> Bool {
        let rows = prompt.split(whereSeparator: \.isNewline).compactMap { optionLabel(of: String($0)) }
        return choices.contains(where: isMenuOption)
            || (rows.contains { $0.hasPrefix(stopLabel) } && rows.contains { $0.hasPrefix(waitLabel) })
    }

    /// The "Wait here" option on the live menu, found by its exact label; nil for any other screen,
    /// for a list that offers it twice, and for a label that also names stop, credits or an upgrade.
    static func waitChoice(on screen: String) -> TerminalChoice? {
        let choices = TerminalChoiceParser.choices(in: screen)
        guard isMenu(choices: choices.map(\.plainLabel)) else { return nil }
        let waits = choices.filter { isWaitLabel($0.plainLabel) }
        guard waits.count == 1, let wait = waits.first else { return nil }
        return wait
    }

    /// The option to choose now: only after a proven reset, never while the CLI reports the limit.
    /// The reset is the time the wait option names; `resetsAt`, the one the transcript named, counts
    /// only for a label without a readable time. Either holds for `resetWindow` after it passed, so a
    /// Cockpit started after the reset continues the menu, and an earlier limit's reset proves nothing.
    static func continuation(screen: String, resetsAt: Date?, limited: Bool, now: Date) -> TerminalChoice? {
        guard !limited, let wait = waitChoice(on: screen),
              let reset = namedReset(in: wait.plainLabel, now: now) ?? resetsAt,
              now >= reset.addingTimeInterval(resetGrace), now.timeIntervalSince(reset) <= resetWindow
        else { return nil }
        return wait
    }

    /// "… at 2am", "… at 7:30pm (Europe/Berlin)" → that time's latest occurrence at or before `now`.
    static func namedReset(in label: String, now: Date, calendar base: Calendar = .current) -> Date? {
        let pattern = #"at (\d{1,2})(?::(\d{2}))?\s*(am|pm)(?:\s*\(([^)]+)\))?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)),
              let hour = group(1, of: match, in: label).flatMap(Int.init), (1 ... 12).contains(hour)
        else { return nil }
        let minute = group(2, of: match, in: label).flatMap(Int.init) ?? 0
        let afternoon = group(3, of: match, in: label)?.lowercased() == "pm"
        var calendar = base
        if let zone = group(4, of: match, in: label).flatMap(TimeZone.init(identifier:)) {
            calendar.timeZone = zone
        }
        guard minute < 60, let today = calendar.date(
            bySettingHour: hour % 12 + (afternoon ? 12 : 0), minute: minute, second: 0, of: now,
        ) else { return nil }
        return today > now ? calendar.date(byAdding: .day, value: -1, to: today) : today
    }

    private static func group(_ index: Int, of match: NSTextCheckingResult, in text: String) -> String? {
        Range(match.range(at: index), in: text).map { String(text[$0]) }
    }

    /// The CLI says the limit holds for the whole account (the 5-hour or weekly window, or the menu
    /// itself), not for one model: another model on the same account would hit it at once.
    static func isAccountWide(screen: String) -> Bool {
        let tail = screen.split(whereSeparator: \.isNewline).suffix(16).joined(separator: "\n").lowercased()
        let named = isShown(on: screen) || accountWidePhrases.contains { tail.contains($0) }
        return named && !modelNames.contains { tail.contains($0 + " limit") || tail.contains("limit for " + $0) }
    }

    static func isWaitLabel(_ label: String) -> Bool {
        let lowered = label.lowercased()
        guard label == waitLabel || label.hasPrefix(waitLabel + " at ") else { return false }
        return !["stop", "credit", "upgrade", "fund"].contains { lowered.contains($0) }
    }

    private static func isMenuOption(_ label: String) -> Bool {
        label.hasPrefix(stopLabel) || label.hasPrefix(waitLabel)
    }

    /// "❯ 2. Wait here, …" → "Wait here, …"; nil for a row that is no numbered option.
    private static func optionLabel(of row: String) -> String? {
        guard let range = row.range(of: #"^[\s│]*[❯›>]?\s*\d{1,2}\.\s+"#, options: .regularExpression)
        else { return nil }
        return row[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " │"))
    }

    private static let accountWidePhrases = [
        "5-hour limit", "five-hour limit", "session limit", "weekly limit", "usage limit reached",
        "hit your limit",
    ]
    private static let modelNames = ["opus", "sonnet", "haiku", "fable"]
}

/// Delivery and the switch refuse a tile the limit stops; after the reset the menu goes on by itself.
extension CockpitRootView {
    /// A Claude tile that shows the limit menu or whose CLI reports a running limit takes no handover
    /// and no peer message: typed into it they opened the menu and hung there (21.11.2026).
    func refusesLimitedDelivery(_ id: SessionID) -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == id }), session.isClaudeSession
        else { return false }
        let screen = runtimeStore.runtime(for: id)?.lifecycle.liveScreenText ?? ""
        return Self.refusesLimitedDelivery(screen: screen, limited: ClaudeActivityMonitor.shared.limited.contains(id))
    }

    nonisolated static func refusesLimitedDelivery(screen: String, limited: Bool) -> Bool {
        limited || ClaudeUsageLimitMenu.isShown(on: screen)
    }

    /// Before anything is quiesced: a model switch on the account whose whole limit stops the source
    /// helps nothing; the new model hits the same limit, and its handover opened the menu.
    func requireRuntimeSwitchOutsideAccountLimit(_ intent: RuntimeSwitchIntent, source: WorkspaceSession) throws {
        guard source.isClaudeSession, intent.target.accountID == source.accountID else { return }
        let screen = runtimeStore.runtime(for: source.id)?.lifecycle.liveScreenText ?? ""
        try Self.requireOutsideAccountLimit(
            screen: screen, limited: ClaudeActivityMonitor.shared.limited.contains(source.id),
        )
    }

    /// A menu whose reset has passed stops nothing any more; the switch is then no longer refused.
    nonisolated static func requireOutsideAccountLimit(screen: String, limited: Bool, now: Date = Date()) throws {
        let menuHolds = ClaudeUsageLimitMenu.isShown(on: screen)
            && ClaudeUsageLimitMenu.continuation(screen: screen, resetsAt: nil, limited: false, now: now) == nil
        guard limited || menuHolds, ClaudeUsageLimitMenu.isAccountWide(screen: screen) else { return }
        throw NativeControlError("""
        Das Nutzungslimit gilt für das ganze Konto; ein anderes Modell auf demselben Konto stößt sofort \
        an dasselbe Limit. Wechsle auf ein anderes Konto oder warte den Reset ab, die Kachel setzt \
        danach selbst fort.
        """)
    }

    /// The handover is typed only into a tile the limit does not stop: one that shows the menu, or
    /// whose whole account the limit stops. A model's own limit stays the reason to switch models.
    /// Only the started target counts; the source's own limit is what a switch to another account ends.
    func requireRuntimeSwitchTargetUnlimited(_ id: SessionID, sourceProcess: Int32?) throws {
        guard workspaceSessions.first(where: { $0.id == id })?.isClaudeSession == true,
              let process = runtimeStore.runtime(for: id)?.lifecycle.processIdentifier, process != sourceProcess
        else { return }
        let screen = runtimeStore.runtime(for: id)?.lifecycle.liveScreenText ?? ""
        try Self.requireHandoverTarget(screen: screen, limited: ClaudeActivityMonitor.shared.limited.contains(id))
    }

    nonisolated static func requireHandoverTarget(screen: String, limited: Bool) throws {
        guard ClaudeUsageLimitMenu.isShown(on: screen)
            || (limited && ClaudeUsageLimitMenu.isAccountWide(screen: screen)) else { return }
        throw NativeControlError(handoverTargetLimited)
    }

    /// Named so the package check can tell it from a final refusal: right after the restart the tile
    /// still shows the source's limit on screen and in the monitor (TC#292), so the package waits.
    nonisolated static let handoverTargetLimited = """
    Die Kachel zeigt Claudes Limit-Menü oder steht im Nutzungslimit; die Übergabe wird nicht \
    hineingetippt.
    """

    /// After a proven reset a menu still on screen relaunches with `--resume` and continues over the
    /// tile's native peer channel — never pressing a menu key (option 3 costs money; TC#268 P8).
    func continueClaudeLimitMenusAfterReset(now: Date = Date()) {
        let state = ClaudeUsageLimitMenu.Progress.self
        state.note(resets: ClaudeActivityMonitor.shared.limitResets)
        // Only a tile with a selection on screen is read again; the menu is one.
        let selecting = CodexScreenActivity.shared.selections
        for session in workspaceSessions where session.isClaudeSession && selecting[session.id] != nil {
            guard let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
                  let permit = CockpitGlobalStopPolicy.shared.workPermit(),
                  ClaudeUsageLimitMenu.mayRelaunchAfterReset(
                      running: lifecycle.isRunning,
                      typedRecently: ClaudeUserInput.typedRecently(lifecycle.lastUserKeystroke, now: now),
                      mayPress: state.mayPress(session.id, now: now),
                      inFlight: state.inFlight.contains(session.id),
                      scopeStopped: scopeStopped(session),
                      hasWorkPermit: true,
                      reserveBlocked: CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil,
                      failures: state.failures[session.id] ?? 0,
                  )
            else { continue }
            let screen = lifecycle.liveScreenText
            guard let wait = ClaudeUsageLimitMenu.continuation(
                screen: screen, resetsAt: state.resets[session.id],
                limited: ClaudeActivityMonitor.shared.limited.contains(session.id), now: now,
            ) else { continue }
            // Re-read the menu right before acting so a screen that already moved on is untouched.
            guard ClaudeUsageLimitMenu.waitChoice(on: lifecycle.liveScreenText) == wait else { continue }
            state.pressed(session.id, at: now)
            state.inFlight.insert(session.id)
            relaunchLimitMenuAfterReset(session, permit: permit, now: now)
        }
    }

    private func relaunchLimitMenuAfterReset(
        _ session: WorkspaceSession, permit: CockpitGlobalStopPermit, now: Date,
    ) {
        let state = ClaudeUsageLimitMenu.Progress.self
        let id = session.id.rawValue.uuidString
        Task {
            defer { state.inFlight.remove(session.id) }
            do {
                try await relaunchClaude(session, model: session.model, effort: session.reasoning)
                state.failures[session.id] = nil
                WatchdogSlashFallback.clearFeedback(kind: .limitMenuContinuation, sessionID: session.id)
                // A turn the relaunch cut off already goes on by itself (`CockpitTurnContinuation`).
                if CockpitClaudeContinuations.running[session.id] == nil,
                   !CockpitTurnContinuation.cutOff.contains(session.id.rawValue),
                   !CockpitManualGoalPauses.holds(session) {
                    sendToClaudeWhenReady(ClaudeUsageLimitMenu.continuationMessage, sessionID: session.id)
                }
                CockpitOrchestrationLog.logger.notice(
                    "limit menu continued via relaunch (no keys): \(id, privacy: .public)",
                )
            } catch {
                state.failures[session.id, default: 0] += 1
                await recoverOriginalClaudeAfterSwitch(session, permit: permit)
                let minute = Int(now.timeIntervalSince1970 / 60)
                if let entry = WatchdogSlashFallback.record(
                    kind: .limitMenuContinuation, sessionID: session.id, typedFallback: false,
                    reason: "Relaunch nach Limit-Reset fehlgeschlagen (\(error.localizedDescription))",
                    dedupKey: "limit-menu|\(id)|\(minute)",
                ) {
                    CockpitAccountWorkReserve.shared.inputFeedback[session.id] = entry.noticeText
                }
            }
        }
    }
}

extension ClaudeUsageLimitMenu {
    /// Each tile's last named reset and last continuation attempt. `limitResets` forgets a reset once
    /// it has passed, so the last one seen is kept here as the proof that it passed.
    @MainActor enum Progress {
        static var resets: [SessionID: Date] = [:]
        static var presses: [SessionID: Date] = [:]
        static var inFlight = Set<SessionID>()
        /// Failed relaunches since the last success; at `maximumRelaunchFailures` the tile is left alone.
        static var failures: [SessionID: Int] = [:]

        static func note(resets named: [SessionID: Date]) {
            resets.merge(named) { _, new in new }
        }

        static func mayPress(_ id: SessionID, now: Date) -> Bool {
            presses[id].map { now.timeIntervalSince($0) >= pressInterval } ?? true
        }

        static func pressed(_ id: SessionID, at now: Date) {
            presses[id] = now
        }
    }
}
