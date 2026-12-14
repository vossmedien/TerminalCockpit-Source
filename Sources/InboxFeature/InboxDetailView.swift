import AutomationDomain
import DesignSystem
import SwiftUI

struct InboxDetailView: View {
    let item: InboxItem
    let controller: InboxController
    let sourceContext: InboxSourceContext
    var shortID: String?
    var blockedCount = 0
    var answerOptions: [String] = []
    var answerStatus: InboxDirectAnswerStatus?
    var answer: (@MainActor (String) -> Void)?
    let openSource: @MainActor (InboxEvent) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                let role = item.event.signalRole
                HStack(spacing: CockpitSpacing.small) {
                    if !role.label.isEmpty {
                        Text(verbatim: role.label.uppercased()).font(.caption.weight(.bold)).foregroundStyle(role.text)
                    }
                    if let shortID {
                        InboxShortIDText(shortID: shortID)
                    }
                    Spacer(minLength: 0)
                }
                if blockedCount > 0 {
                    let text = blockedCount == 1
                        ? String(localized: "1 Auftrag wartet auf diese Entscheidung", bundle: .main)
                        : String(localized: "\(blockedCount) Aufträge warten auf diese Entscheidung", bundle: .main)
                    HStack(spacing: CockpitSpacing.xSmall) {
                        Circle().fill(CockpitSignal.action).frame(width: 6, height: 6).accessibilityHidden(true)
                        Text(verbatim: text)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(CockpitSignal.actionText)
                    }
                    .padding(.horizontal, CockpitSpacing.small + 2)
                    .padding(.vertical, CockpitSpacing.xSmall)
                    .background(Capsule().fill(CockpitSignal.surfaceRaised))
                    .overlay(Capsule().strokeBorder(CockpitSignal.stroke))
                }
                Text(item.event.title).font(.cockpitSignal(.title2)).textSelection(.enabled)
                Text(verbatim: sourceContext.label(for: item.event.source)).foregroundStyle(CockpitSignal.secondary)
                HStack {
                    Text(item.event.source.label)
                    Spacer()
                    Text(item.event.createdAt, format: .dateTime.day().month().hour().minute())
                }.font(.caption).foregroundStyle(CockpitSignal.secondary)
                let content = InboxMessageContent(event: item.event)
                Label(content.status, systemImage: item.event.kind.symbol).font(.callout)
                    .foregroundStyle(item.event.signalRole.text)
                Text(verbatim: content.nextStep).font(.callout).foregroundStyle(CockpitSignal.secondary)
                if item.disposition.visibility == .ignored {
                    Text("Ausgeblendet; der Status der Quelle bleibt unverändert.", bundle: .main)
                        .foregroundStyle(CockpitSignal.secondary)
                }
                if let until = item.disposition.snoozedUntil, until > Date() {
                    Text("Zurückgestellt bis \(until.formatted(date: .abbreviated, time: .shortened))", bundle: .main)
                        .font(.callout).foregroundStyle(CockpitSignal.secondary)
                }
                Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
                Text(item.event.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
                if showsDirectAnswer {
                    directAnswerSection
                }
                actions
            }.padding(22)
        }
    }

    private var showsDirectAnswer: Bool {
        (!answerOptions.isEmpty && answer != nil && item.event.status != .resolved) || answerStatus != nil
    }

    private var directAnswerSection: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small + 2) {
            if !answerOptions.isEmpty, let answer, item.event.status != .resolved {
                Text("Entscheidung direkt beantworten", bundle: .main)
                    .font(.caption.weight(.bold)).foregroundStyle(CockpitSignal.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: CockpitSpacing.small) { answerButtons(answer) }
                    VStack(alignment: .leading, spacing: CockpitSpacing.small) { answerButtons(answer) }
                }
                .disabled(answerStatus?.isDelivering == true || controller.isUpdating)
            }
            if let status = answerStatus {
                directAnswerStatusView(status)
            }
        }
        .padding(CockpitSpacing.medium + 2).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(CockpitSignal.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(CockpitSignal.stroke))
    }

    private func answerButtons(_ submit: @escaping @MainActor (String) -> Void) -> some View {
        ForEach(Array(answerOptions.enumerated()), id: \.offset) { index, option in
            if index == 0 {
                Button(option) { submit(option) }.buttonStyle(CockpitSignalActionButtonStyle())
                    .accessibilityIdentifier("inbox.answer.option.\(index)")
            } else {
                Button(option) { submit(option) }.buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .accessibilityIdentifier("inbox.answer.option.\(index)")
            }
        }
    }

    private func directAnswerStatusView(_ status: InboxDirectAnswerStatus) -> some View {
        let color: Color = switch status {
        case .delivering: CockpitSignal.workingText
        case .delivered: CockpitSignal.doneText
        case .failed: CockpitSignal.actionText
        }
        return HStack(alignment: status.isDelivering ? .center : .firstTextBaseline, spacing: CockpitSpacing.small) {
            switch status {
            case .delivering: ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
            case .delivered:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(color).accessibilityHidden(true)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(color).accessibilityHidden(true)
            }
            Text(verbatim: status.label).font(.callout.weight(.semibold)).foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .accessibilityIdentifier("inbox.answer.status")
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(String(localized: "Quelle / aktuellen Auftrag öffnen", bundle: .main)) {
                openSource(item.event)
            }.disabled(!hasSource)
            Button(item.isUnread ? "Als gelesen markieren" : "Als ungelesen markieren") {
                Task {
                    if item.isUnread {
                        await controller.markRead(item)
                    } else {
                        await controller.markUnread(item)
                    }
                }
            }
            HStack(spacing: CockpitSpacing.small) {
                if item.disposition.visibility != .normal || item.disposition.snoozedUntil != nil {
                    Button(String(localized: "Wieder anzeigen", bundle: .main)) {
                        Task { await controller.setVisibility(.normal, for: item) }
                    }
                } else {
                    Button(String(localized: "Diese Meldung ignorieren", bundle: .main)) {
                        Task { await controller.setVisibility(.ignored, for: item) }
                    }
                    Button(String(localized: "30 Minuten zurückstellen", bundle: .main)) {
                        Task { await controller.snooze(item, until: Date().addingTimeInterval(1800)) }
                    }
                }
                if item.disposition.visibility != .archived {
                    Button(String(localized: "Archivieren", bundle: .main)) {
                        Task { await controller.setVisibility(.archived, for: item) }
                    }
                }
            }
            Text("Diese Aktionen ändern die Sichtbarkeit, nicht den zugrunde liegenden Auftrag.", bundle: .main)
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
        .buttonStyle(CockpitSignalCapsuleButtonStyle())
        .disabled(controller.isUpdating)
    }

    private var hasSource: Bool {
        let source = item.event.source
        return source.sessionID != nil || source.scheduleID != nil || source.mailReference != nil
            || source.workPackageID != nil || source.questionID != nil
    }
}
