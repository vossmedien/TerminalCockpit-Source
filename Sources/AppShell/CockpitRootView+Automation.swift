import AutomationDomain
import CoreDomain
import Foundation
import InboxFeature
import MailboxFeature
import SchedulingFeature
import SwiftUI

extension CockpitRootView {
    func automationMenu(for session: WorkspaceSession?) -> some View {
        Menu {
            if let session {
                Button("Aktion für aktuelle Session planen", systemImage: "calendar.badge.plus") {
                    requestScheduledAction(for: session)
                }
                Divider()
            }
            Button("Mitteilungen", systemImage: "tray") { automationSection = .inbox }
            Button("Geplante Aktionen", systemImage: "calendar.badge.clock") { automationSection = .schedules }
            Button("Mail", systemImage: "envelope") { automationSection = .mail }
        } label: {
            Label("Aufgaben und Mitteilungen", systemImage: "tray")
        }
        .disabled(automation == nil || !isPrimaryWindow)
    }

    @ViewBuilder
    func automationPanel(section: CockpitAutomationPanel.Section) -> some View {
        if let automation {
            CockpitAutomationPanel(
                coordinator: automation, targets: scheduledTargetOptions, accounts: scheduledAccountOptions,
                projects: mailWorkProjectOptions, section: section, sourceContext: automationInboxSourceContext,
                openSource: openAutomationSource, delegateMail: { request in
                    guard isPrimaryWindow, didBootstrapWorkspace else {
                        throw AutomationStoreError.invalidInput("Das Hauptfenster ist noch nicht bereit.")
                    }
                    try await automation.delegateMail(request)
                },
            )
            .toolbar {
                Button("Schließen") { automationSection = nil }.keyboardShortcut(.cancelAction)
            }
        }
    }

    var automationInboxSourceContext: InboxSourceContext {
        guard didBootstrapWorkspace else { return .init() }
        let projects = projectController.listedProjects
        let sessions = workspaceSessions
        return InboxSourceContext(
            projectNames: projects.reduce(into: [:]) { $0[$1.id] = $1.name },
            sessions: sessions.reduce(into: [:]) { values, session in
                values[session.id] = .init(
                    name: session.session, projectID: session.projectID,
                    accountID: session.accountID, threadID: session.threadID,
                )
            },
        )
    }

    func startAutomationIfReady() {
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else { return }
        configureLiveAutomationInputs()
        questionCenter.suppressesAttention = { question, now in
            // A question YOLO answers after its owner's grace rings nowhere before (W10).
            if yoloHoldsAttention(question, now: now) {
                return true
            }
            guard let source = inboxQuestionOccurrence(question), let automation else { return false }
            return automation.inboxProjection.suppressesAttention(for: source, at: now)
        }
        // The launch hold starts no scheduled run and consumes no handback; its release calls this again.
        guard !recoveryDecisionGate.holdsAutomaticWork else { return }
        // A signal received by a background window cannot consume a durable handback yet.
        CockpitLeadHandbackObservation.signal()
        automation?.start()
    }

    func requestScheduledAction(for session: WorkspaceSession) {
        guard isPrimaryWindow, automation != nil,
              let target = scheduledTargetOptions.first(where: { $0.id == "session:" + session.id.rawValue.uuidString })
        else {
            projectNotice = .init(
                title: "Session nicht verfügbar",
                message: "Die feste Zielsession muss zuerst verbunden sein.",
            )
            return
        }
        pendingScheduledTarget = .init(target: target.target)
    }

    @ViewBuilder
    func contextualScheduleEditor(_ presentation: ScheduledTargetPresentation) -> some View {
        if let automation {
            ScheduledActionEditor(
                targets: scheduledTargetOptions, preferredTarget: presentation.target,
                accounts: scheduledAccountOptions, externalError: automation.scheduling.error,
                save: { action in
                    Task {
                        await automation.scheduling.save(action, expectedRevision: nil)
                        if automation.scheduling.error == nil {
                            pendingScheduledTarget = nil
                        }
                    }
                }, cancel: { pendingScheduledTarget = nil },
            )
        }
    }

    var scheduledTargetOptions: [ScheduledTargetOption] {
        let projects = projectController.listedProjects.filter { projectController.isReachable($0) }
        let sessions = workspaceSessions.filter { session in
            projects.contains { $0.id == session.projectID }
                && scheduledAccountOptions.contains { $0.id == session.accountID }
                && session.threadID != nil && !session.hasRestorationFailure
        }.map { session in
            ScheduledTargetOption(
                id: "session:" + session.id.rawValue.uuidString,
                title: session.project + " · " + session.session,
                target: .session(.init(
                    sessionID: session.id, projectID: session.projectID, accountID: session.accountID,
                    provider: automationProvider(for: session.accountID), threadID: session.threadID,
                )),
            )
        }
        return [.init(id: "orchestrator", title: "Orchestrator", target: .orchestrator(projectID: nil))]
            + projects.map {
                .init(id: "project:" + $0.id.rawValue.uuidString, title: $0.name, target: .project($0.id))
            } + sessions
    }

    var scheduledAccountOptions: [ScheduledAccountOption] {
        accountController.accounts.map {
            .init(
                id: $0.id,
                title: $0.alias + " · " + $0.shortProfileIdentifier,
                provider: automationProvider(for: $0.id),
            )
        } + ClaudeAccountsController.shared.accounts.map {
            .init(id: $0.id, title: $0.alias, provider: RuntimeProviderID.claude.rawValue)
        }
    }

    var mailWorkProjectOptions: [MailWorkProjectOption] {
        projectController.listedProjects.filter { projectController.isReachable($0) }
            .map { .init(id: $0.id, title: $0.name) }
    }

    func automationProvider(for accountID: AccountID) -> String {
        RuntimeProviderCatalog.provider(
            of: accountID,
            deepSeekAccountIDs: Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id)),
        ).rawValue
    }

    func openAutomationSource(_ event: InboxEvent) {
        guard isPrimaryWindow else { return }
        let stored = event.source.sessionID.flatMap { id in
            workspaceSessions.first(where: {
                $0.id == id && (event.source.projectID == nil || $0.projectID == event.source.projectID)
                    && (event.source.accountID == nil || $0.accountID == event.source.accountID)
                    && (event.source.threadID == nil || $0.threadID == event.source.threadID)
            })
        }
        if let session = inboxSourceSession(event, stored: stored) {
            automationSection = nil
            selectedSessionID = session.id.rawValue
            focus(session)
        } else if let id = event.source.projectID, projectController.listedProjects.contains(where: { $0.id == id }) {
            automationSection = nil
            destination = .project(id)
        } else if event.source.scheduleID != nil {
            automationSection = .schedules
        } else {
            projectNotice = .init(
                title: "Quelle nicht verfügbar",
                message: "Die ursprüngliche Zuordnung ist nicht mehr geöffnet.",
            )
        }
    }
}

struct ScheduledTargetPresentation: Identifiable {
    let id = UUID()
    let target: ScheduledTarget
}
