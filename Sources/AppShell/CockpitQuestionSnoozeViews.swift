import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// The card's clock: "Zurückstellen" for 1 Std., 4 Std. or until tomorrow 08:00, each with the time it
/// comes back (board `docs/design/snooze`). It answers nothing.
struct CockpitQuestionSnoozeMenu: View {
    let snooze: (InboxSnoozeOption) -> Void

    var body: some View {
        Menu {
            Section(String(localized: "Zurückstellen", bundle: .main)) {
                ForEach(InboxSnoozeOption.allCases, id: \.self) { option in
                    Button(Self.title(option, now: Date())) { snooze(option) }
                }
            }
        } label: {
            Image(systemName: "clock").font(.caption.weight(.semibold))
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
        .foregroundStyle(CockpitSignal.secondary)
        .help(String(localized: "Zurückstellen", bundle: .main))
        .accessibilityLabel(String(localized: "Zurückstellen", bundle: .main))
    }

    static func title(_ option: InboxSnoozeOption, now: Date) -> String {
        let time = option.until(from: now).formatted(date: .omitted, time: .shortened)
        switch option {
        case .oneHour: return String(localized: "1 Std. · bis \(time)", bundle: .main)
        case .fourHours: return String(localized: "4 Std. · bis \(time)", bundle: .main)
        case .tomorrowMorning where Calendar.current.isDate(option.until(from: now), inSameDayAs: now):
            return String(localized: "Bis 08:00", bundle: .main)
        case .tomorrowMorning: return String(localized: "Bis morgen 08:00", bundle: .main)
        }
    }

    /// "bis 15:40" today, otherwise with the day: "bis morgen 08:00" reads as a date on the next day.
    static func untilLabel(_ until: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = until.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(until, inSameDayAs: now) {
            return String(localized: "bis \(time)", bundle: .main)
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(until, inSameDayAs: tomorrow) {
            return String(localized: "bis morgen \(time)", bundle: .main)
        }
        return String(localized: "bis \(until.formatted(date: .abbreviated, time: .shortened))", bundle: .main)
    }
}

/// The folded group under the stack: "Zurückgestellt (n)", each with the time it comes back and
/// "Zurückholen". Folded by default: what is put off should not take the user's eye.
struct CockpitSnoozedQuestionsGroup: View {
    let snoozed: [CockpitSnoozedQuestion]
    let bringBack: (CockpitQuestion) -> Void
    @State var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: CockpitSpacing.xSmall) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2.weight(.bold))
                    Text(String(localized: "Zurückgestellt (\(snoozed.count))", bundle: .main))
                        .font(.caption.weight(.bold))
                }
                .foregroundStyle(CockpitSignal.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(CockpitRowButtonStyle())
            .accessibilityHint(String(localized: "Zeigt die zurückgestellten Rückfragen", bundle: .main))
            if expanded {
                ForEach(snoozed) { item in
                    row(item)
                }
            }
        }
        .padding(.horizontal, CockpitSpacing.medium)
        .padding(.vertical, CockpitSpacing.small)
        .frame(width: CockpitNoticeLayout.width, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: CockpitSignal.rowRadius + 2, style: .continuous)
                .fill(CockpitSignal.surface),
        )
        .overlay(
            RoundedRectangle(cornerRadius: CockpitSignal.rowRadius + 2, style: .continuous)
                .strokeBorder(CockpitSignal.stroke, style: StrokeStyle(lineWidth: 1, dash: [4, 3])),
        )
    }

    private func row(_ item: CockpitSnoozedQuestion) -> some View {
        HStack(spacing: CockpitSpacing.small) {
            Text(verbatim: item.question.asker).font(.caption.weight(.semibold)).lineLimit(1)
                .foregroundStyle(CockpitSignal.paper)
            Text(verbatim: CockpitQuestionPopups.firstLine(of: item.question)).font(.caption).lineLimit(1)
                .foregroundStyle(CockpitSignal.secondary)
            Spacer(minLength: CockpitSpacing.xSmall)
            Text(verbatim: CockpitQuestionSnoozeMenu.untilLabel(item.until)).font(.caption)
                .foregroundStyle(CockpitSignal.secondary).fixedSize()
            Button(String(localized: "Zurückholen", bundle: .main)) { bringBack(item.question) }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .font(.caption2).lineLimit(1).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

/// "×3" on a row that stands for repeats of the same session and cause (`CockpitQuestionGroup`).
struct CockpitQuestionGroupCount: View {
    let count: Int

    var body: some View {
        Text(verbatim: "×\(count)").font(.caption2.weight(.heavy))
            .foregroundStyle(CockpitSignal.paper)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(CockpitSignal.surfaceRaised))
            .accessibilityLabel(String(localized: "\(count) gleichartige Rückfragen", bundle: .main))
    }
}
