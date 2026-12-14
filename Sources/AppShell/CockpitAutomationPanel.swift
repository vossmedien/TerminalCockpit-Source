import AutomationDomain
import BoardFeature
import CockpitInboxFeature
import DesignSystem
import InboxFeature
import MailboxFeature
import SchedulingFeature
import SwiftUI

public struct CockpitAutomationPanel: View {
    public enum Section: String,
        CaseIterable, Identifiable {
        case inbox = "Mitteilungen", schedules = "Geplante Aktionen", mail = "Mail"
        public var id: String {
            rawValue
        }

        /// The tab's word on the board (`Automatik`): "Termine" stands for scheduled actions.
        var title: String {
            switch self {
            case .inbox: String(localized: "Mitteilungen", bundle: .main)
            case .schedules: String(localized: "Termine", bundle: .main)
            case .mail: String(localized: "Mail", bundle: .main)
            }
        }
    }

    private let coordinator: CockpitAutomationCoordinator
    private let targets: [ScheduledTargetOption]
    private let accounts: [ScheduledAccountOption]
    private let projects: [MailWorkProjectOption]
    private let sourceContext: InboxSourceContext
    private let openSource: @MainActor (InboxEvent) -> Void
    private let delegateMail: @MainActor (MailWorkRequest) async throws -> Void
    @State private var section: Section
    @State private var mailbox: MailboxController?
    @State private var workMail: SelectedAutomationMail?
    @State private var scheduleMail: SelectedAutomationMail?
    @State private var error: String?

    public init(
        coordinator: CockpitAutomationCoordinator, targets: [ScheduledTargetOption],
        accounts: [ScheduledAccountOption], projects: [MailWorkProjectOption], section: Section = .inbox,
        sourceContext: InboxSourceContext = .init(),
        openSource: @escaping @MainActor (InboxEvent) -> Void,
        delegateMail: @escaping @MainActor (MailWorkRequest) async throws -> Void,
    ) {
        self.coordinator = coordinator
        self.targets = targets
        self.accounts = accounts
        self.projects = projects
        self.sourceContext = sourceContext
        self.openSource = openSource
        self.delegateMail = delegateMail
        _section = State(initialValue: section)
    }

    /// Distinct, so one text from both sources shows once and keeps a unique list identity.
    private var errorMessages: [String] {
        Array(Set([error, coordinator.inboxProjection.error].compactMap(\.self))).sorted()
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            AutomationDependencyDiagnosticView(scheduling: coordinator.scheduling, mailbox: mailbox)
            ForEach(errorMessages, id: \.self) { message in
                Text(message).font(.callout).foregroundStyle(CockpitSignal.actionText).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, CockpitSpacing.xLarge).padding(.top, CockpitSpacing.small)
            }
            switch section {
            case .inbox:
                InboxView(
                    controller: coordinator.inbox,
                    sourceContext: sourceContext,
                    decisionOverlay: CockpitQuestionShortIDs.shared.inboxDecisionOverlay(for: coordinator.inbox.items),
                    openSource: openSource,
                    answerOptions: { item in BoardReviewUnverifiable.options(for: item.id) },
                    answerStatus: { item in CockpitBoardUnverifiable.shared.deliveryStates[item.id] },
                    answerItem: { item, option in
                        CockpitBoardUnverifiable.shared.submitUserAnswer(for: item, option: option)
                    },
                )
            case .schedules: SchedulingView(controller: coordinator.scheduling, targets: targets, accounts: accounts)
            case .mail:
                if let mailbox {
                    MailboxView(controller: mailbox)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .foregroundStyle(CockpitSignal.paper)
        .cockpitSignalSheet()
        .frame(minWidth: 800, minHeight: 560)
        .onChange(of: coordinator.inboxProjection.mirroredItems) { _, _ in
            guard section == .inbox else { return }
            Task { await coordinator.inbox.refresh() }
        }
        .task {
            guard mailbox == nil else { return }
            mailbox = MailboxController(registry: coordinator.mailSources, callbacks: .init(
                createWorkPackage: { workMail = .init(message: $0) },
                scheduleSelection: { message in
                    scheduleMail = .init(message: message, query: MailQuery(
                        sender: mailbox?.sender, accountID: message.reference.accountID,
                        mailboxID: mailbox?.selectedMailboxID, subject: mailbox?.subject,
                    ))
                },
            ))
        }
        .cockpitSheet(item: $workMail) { selected in
            MailWorkRequestEditor(message: selected.message, projects: projects, submit: { request in
                try await delegateMail(request)
                workMail = nil
                error = nil
            }, cancel: { workMail = nil })
        }
        .cockpitSheet(item: $scheduleMail) { selected in
            ScheduledActionEditor(
                targets: targets, mailSelection: .message(selected.message.reference),
                accounts: accounts, latestMailQuery: selected.query,
                externalError: coordinator.scheduling.error, save: { action in
                    Task {
                        await coordinator.scheduling.save(action, expectedRevision: nil)
                        if coordinator.scheduling.error == nil {
                            scheduleMail = nil
                        }
                    }
                }, cancel: { scheduleMail = nil },
            )
        }
    }
}

private extension CockpitAutomationPanel {
    /// Title and tab capsules; closing stays in the sheet's toolbar (`CockpitRootView+Automation`).
    var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: CockpitSpacing.medium) {
                Text("Automatik", bundle: .main).font(.cockpitSignal(.title2))
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: CockpitSpacing.small - 2) {
                    ForEach(Section.allCases) { tab in
                        Button(tab.title) { section = tab }
                            .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: section == tab))
                            .accessibilityAddTraits(section == tab ? [.isSelected] : [])
                    }
                }
                .padding(.leading, CockpitSpacing.medium)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, CockpitSpacing.xLarge)
            .padding(.top, CockpitSpacing.large)
            .padding(.bottom, CockpitSpacing.medium)
            Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
        }
    }
}

private struct SelectedAutomationMail: Identifiable {
    let message: MailMessageSnapshot
    var query: MailQuery?
    var id: String {
        message.reference.sourceReference
    }
}
