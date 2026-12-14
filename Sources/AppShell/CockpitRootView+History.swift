import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SwiftUI

extension CockpitRootView {
    func ensureHistorySummary() {
        guard historySummary == nil else { return }
        historySummary = CockpitHistorySummaryController(
            capture: { _, sources in try await captureHistory(sources) },
            generate: generateHistorySummary,
            cancel: { id in await sessionSummaryGenerator?.cancel(requestID: id) },
        )
    }

    /// The general history (⌘Y, sidebar "Verlauf", "↗" of the session column).
    func openHistory() {
        ensureHistorySummary()
        navigate(to: .history)
    }

    /// The one ⌘Y registration; the toolbar's history button (P2) calls `openHistory` without its own key.
    var historyShortcut: some View {
        Button(String(localized: "Verlauf", bundle: .main), action: openHistory)
            .keyboardShortcut("y", modifiers: .command)
            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }

    /// The summary card's state is read here, in the workspace region's body, and handed over as values:
    /// read only inside the history view, a new controller or loaded models would not reach the card.
    var historyWorkspace: some View {
        CockpitHistoryTimeline(
            store: .shared, refresh: { force in await refreshHistoryTimeline(force: force) },
            canOpenSession: { historySession($0) != nil }, openSession: openHistorySession,
            summary: historySummary.map { controller in
                CockpitHistorySummaryInputs(
                    sources: allWorkspaceSessions.map(historySource), summary: controller, targets: summaryTargets,
                    defaultTarget: summaryDefaultTarget, loadTargets: { await loadSummaryTargets() },
                    open: { source in
                        guard let current = currentHistorySession(source) else {
                            showSessionError(SummaryError.unavailable)
                            return
                        }
                        openRecentSession(current.id)
                    },
                )
            },
        )
        .onAppear(perform: ensureHistorySummary)
    }

    func historySession(_ sessionID: String) -> WorkspaceSession? {
        allWorkspaceSessions.first { $0.id.rawValue.uuidString.caseInsensitiveCompare(sessionID) == .orderedSame }
    }

    func openHistorySession(_ sessionID: String) {
        guard let session = historySession(sessionID) else {
            showSessionError(SummaryError.unavailable)
            return
        }
        openRecentSession(session.id)
    }

    /// `force` reads now; otherwise only when the loaded history is older than the store's minimum age, so
    /// the main-actor input below is built at most that often.
    func refreshHistoryTimeline(force: Bool) async {
        let store = CockpitHistoryTimelineStore.shared
        guard store.needsRefresh(force: force) else { return }
        await store.refresh(historyTimelineInput())
    }

    /// Names, handbacks and mirrored messages from the main actor; the store reads the rest off it. Messages
    /// come from the hot sessions only: an archived tile mirrors nothing new.
    func historyTimelineInput() -> CockpitHistoryTimelineInput {
        let sessions = allWorkspaceSessions
        let hot = windowRegistry.workspaceSessions
        let messages = CompanionSessionHistoryEntry.entries(in: companionSessions(in: hot)).map { entry in
            ActivityTimelineSources.Message(
                id: entry.sessionID.uuidString + "|" + entry.id, at: entry.date, project: entry.project,
                sessionID: entry.sessionID.uuidString, session: entry.session, isReport: entry.kind == .report,
                text: entry.text,
            )
        }
        let projects = projectController.projects
        return CockpitHistoryTimelineInput(
            projectNames: Dictionary(
                projects.map { ($0.id.rawValue.uuidString.lowercased(), $0.name) },
                uniquingKeysWith: { first, _ in first },
            ),
            sessionNames: Dictionary(
                sessions.map { ($0.id.rawValue.uuidString.lowercased(), $0.session) },
                uniquingKeysWith: { first, _ in first },
            ),
            folders: projects.map {
                .init(project: $0.name, projectID: $0.id.rawValue.uuidString, path: $0.canonicalPath)
            },
            handbacks: CockpitLeadHandbackObservation.snapshot.map { $0.handbacks + $0.settledHandbacks }
                ?? CockpitLeadHandbackObservation.receipts,
            messages: messages,
            completionStore: persistenceController.completionStore, jev: CockpitJev.shared.desk,
        )
    }

    func openSessionHistory() {
        ensureHistorySummary()
        if destination == .agents || destination == .history {
            destination = .allProjects
        }
        if selectedSessionID == nil {
            selectedSessionID = sessionHistoryScope.sorted { $0.displayedActivityAt > $1.displayedActivityAt }.first?.id
                .rawValue
        }
        showsOrchestrationDashboard = false
        showsJevActivity = false
        if focusedSessionID != nil {
            dismissFocusedSession()
        }
        showsSessionHistory = true
    }

    @ViewBuilder
    var sessionHistoryView: some View {
        if let chat = selectedHistoryChat {
            chatConversation(chat)
        } else if let historySummary {
            CockpitSessionHistoryView(
                items: sessionHistoryItems, sources: sessionHistoryScope.map(historySource),
                store: .shared,
                summary: historySummary, targets: summaryTargets, defaultTarget: summaryDefaultTarget,
                loadTargets: {
                    await loadSummaryTargets()
                },
                refresh: { force in
                    await refreshHistoryMessages()
                    await refreshHistoryTimeline(force: force)
                },
                broaden: { selectedSessionID = nil },
                canOpenSession: { historySession($0) != nil },
                openSession: { id in
                    showsSessionHistory = false
                    openHistorySession(id)
                },
                open: { source in
                    guard let current = currentHistorySession(source) else {
                        showSessionError(SummaryError.unavailable)
                        return
                    }
                    showsSessionHistory = false
                    openRecentSession(current.id)
                },
            )
        }
    }

    func historySource(_ session: WorkspaceSession) -> CockpitSessionHistoryItem.Source {
        .init(
            sessionID: session.id, accountID: session.accountID, threadID: session.threadID,
            project: session.project, session: session.session,
            provider: CockpitInventory.provider(session),
            projectID: session.projectID, account: session.account, historyAccountID: session.effectiveHistoryAccountID,
        )
    }

    func currentHistorySession(_ source: CockpitSessionHistoryItem.Source) -> WorkspaceSession? {
        allWorkspaceSessions.first {
            $0.id == source.sessionID && $0.accountID == source.accountID && $0.threadID == source.threadID
                && (source.historyAccountID ?? source.accountID) == $0.effectiveHistoryAccountID
        }
    }

    var sessionHistoryScope: [WorkspaceSession] {
        let sessions = WorkspaceSessionFilter.apply(to: allWorkspaceSessions, destination: destination, query: "")
        if let selectedSessionID, let selected = sessions.first(where: { $0.id.rawValue == selectedSessionID }) {
            return [selected]
        }
        return sessions
    }

    var sessionHistoryItems: [CockpitSessionHistoryItem] {
        let sources = Dictionary(
            sessionHistoryScope.map { ($0.id.rawValue, historySource($0)) },
            uniquingKeysWith: { first, _ in first },
        )
        let mirrored = CompanionSessionHistoryEntry.entries(in: companionSessions(in: sessionHistoryScope))
            .compactMap { entry
                -> CockpitSessionHistoryItem? in
                guard let source = sources[entry.sessionID] else { return nil }
                if entry.kind == .reply, historyMessages.capturedBindings.contains(source.referenceKey) {
                    return nil
                }
                let origin: CockpitSessionHistoryItem.Origin
                if entry.kind == .report {
                    guard let session = allWorkspaceSessions.first(where: { $0.id.rawValue == entry.sessionID }),
                          let report = summaries.result(for: session) else { return nil }
                    origin = .report(requestID: report.requestID)
                } else {
                    origin = .mirroredAssistant(segmentID: entry.id)
                }
                return .init(
                    source: source,
                    origin: origin,
                    time: entry.isObservedTime ? .firstObserved(entry.date) : .native(entry.date),
                    markdown: entry.text,
                )
            }
        let native = historyMessages.items.compactMap { item -> CockpitSessionHistoryItem? in
            guard let source = sources[item.source.sessionID.rawValue],
                  source.referenceKey == item.source.referenceKey else { return nil }
            return .init(source: source, origin: item.origin, time: item.time, markdown: item.markdown)
        }
        return native + mirrored
    }

    func refreshHistoryMessages() async {
        guard await historyMessages.beginRefreshWhenAvailable() else { return }
        defer { historyMessages.finishRefresh() }
        let sources = sessionHistoryScope.sorted { $0.displayedActivityAt > $1.displayedActivityAt }.map(historySource)
        for source in sources {
            guard !Task.isCancelled, showsSessionHistory,
                  sessionHistoryScope.contains(where: { historySource($0).referenceKey == source.referenceKey })
            else { break }
            let captured = await captureHistorySource(source)
            guard !Task.isCancelled, currentHistorySession(source) != nil,
                  sessionHistoryScope.contains(where: { historySource($0).referenceKey == source.referenceKey })
            else { continue }
            historyMessages.capture(captured)
        }
    }

    func captureHistory(_ sources: [CockpitSessionHistoryItem.Source]) async throws -> CockpitHistorySummarySnapshot {
        let started = Date()
        var captured: [CockpitHistorySummarySnapshot.CapturedSource] = []
        for source in sources {
            try Task.checkCancellation()
            await captured.append(captureHistorySource(source))
        }
        for index in captured.indices where currentHistorySession(captured[index].source) == nil {
            captured[index].availability = .bindingChanged
            captured[index].messages = []
        }
        return try .init(sources: captured, captureStartedAt: started, captureFinishedAt: Date())
    }

    private func captureHistorySource(_ source: CockpitSessionHistoryItem.Source) async
        -> CockpitHistorySummarySnapshot.CapturedSource {
        var captured = CockpitHistorySummarySnapshot.CapturedSource(
            source: source, capturedAt: Date(), availability: .unavailable, messages: [],
            scope: "Kein lesbarer Verlauf.",
        )
        guard let session = currentHistorySession(source)
        else { captured.availability = .bindingChanged; return captured }
        guard let history = try? await summaryHistory(session) else { return captured }
        guard currentHistorySession(source) != nil else { captured.availability = .bindingChanged; return captured }
        return .init(
            source: source,
            capturedAt: history.capturedAt,
            availability: history.messages.isEmpty ? .noReadableHistory : .captured,
            messages: history.messages,
            scope: history.scope,
            omittedMessagesAtLeast: history.omittedMessageCount,
        )
    }

    private func generateHistorySummary(
        _ id: UUID, snapshot: CockpitHistorySummarySnapshot, target: CompanionSummaryTarget,
    ) async throws -> CockpitHistorySummaryController.Generated {
        guard let generator = sessionSummaryGenerator, summaryTargets.contains(where: { $0 == target }),
              snapshot.sources.allSatisfy({ currentHistorySession($0.source) != nil })
        else { throw SummaryError.unavailable }
        let accountID = AccountID(rawValue: target.accountID)
        try CockpitAccountWorkReserve.shared.requireWork(accountID)
        let isClaude = target.provider == RuntimeProviderID.claude.rawValue
        let response = try await generator.generate(
            requestID: id, accountID: accountID, prompt: snapshot.prompt(),
            model: .init(model: target.model, reasoningEffort: nil, provider: isClaude ? .claudeCode : .codex),
            claudeConfiguration: isClaude ? ClaudeAccountsController.shared
                .configurationDirectory(for: accountID) : nil,
            authorize: {
                try Task.checkCancellation()
                try await MainActor.run {
                    try CockpitAccountWorkReserve.shared.requireWork(accountID)
                    guard summaryTargets.contains(where: { $0 == target }),
                          snapshot.sources.allSatisfy({ currentHistorySession($0.source) != nil })
                    else { throw SummaryError.unavailable }
                }
            },
        )
        return .init(markdown: response.reply ?? "", model: response.model ?? target.model)
    }
}
