import CompanionAPI
import SwiftUI

/// "Kontingente · N frei · M im Limit" on "Jetzt" (TC#131); one tap opens every account's windows.
/// Hidden while the Mac sent no quota yet (an older Mac). Away from the Mac it keeps the last state
/// and says when that was.
struct NowQuotaRow: View {
    @Environment(CompanionSync.self) private var sync
    let open: () -> Void

    var body: some View {
        // Ticks so "Stand …" appears when the Mac goes quiet, not only on the next change.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            row(now: context.date)
        }
    }

    @ViewBuilder private func row(now: Date) -> some View {
        if let digest = sync.orchestrator?.quotas {
            let picture = CompanionQuotaPicture(digest, now: now)
            let counted = picture.free + picture.out
            Button(action: open) {
                HStack(spacing: 12) {
                    Ring(
                        value: counted == 0 ? nil : Double(picture.free) / Double(counted),
                        tint: picture.free == 0 ? Theme.action : Theme.done, size: 34, lineWidth: 4,
                        showsValue: false,
                    )
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Kontingente").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.paper)
                        Text(Self.counts(picture)).font(.caption).foregroundStyle(Theme.secondary).compactLine()
                        if !sync.isMacOnline(now: now) {
                            Text(QuotaSheet.stand(digest.observedAt)).font(.caption)
                                .foregroundStyle(Theme.workingText).compactLine()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.footnote.weight(.bold)).fixedSymbol()
                        .foregroundStyle(Theme.secondary).accessibilityHidden(true)
                }
                .padding(.horizontal, 14).frame(minHeight: 60)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Theme.surface))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Zeigt alle Konten mit ihren Kontingentfenstern")
            .accessibilityIdentifier("now.quota")
        }
    }

    static func counts(_ picture: CompanionQuotaPicture) -> String {
        String(localized: "\(picture.free) frei · \(picture.out) im Limit")
    }
}

/// Every account by provider with all its windows: a bar, the share left and the reset. The window
/// with the least left decides the account's word: free, "knapp" under a fifth, "im Limit" at 0 %.
struct QuotaSheet: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                content(now: context.date)
            }
            .navigationTitle("Kontingente")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
        .presentationDetents([.large])
        .accessibilityIdentifier("quota.sheet")
    }

    @ViewBuilder private func content(now: Date) -> some View {
        if let digest = sync.orchestrator?.quotas {
            let picture = CompanionQuotaPicture(digest, now: now)
            List {
                Section {
                    Text(NowQuotaRow.counts(picture)).font(.subheadline.weight(.semibold))
                    Label(Self.stand(digest.observedAt), systemImage: "clock")
                        .font(.footnote)
                        .foregroundStyle(sync.isMacOnline(now: now) ? Theme.secondary : Theme.workingText)
                        .accessibilityIdentifier("quota.stand")
                }
                ForEach(picture.groups, id: \.provider) { group in
                    Section(group.provider.isEmpty ? String(localized: "Weitere") : group.provider) {
                        ForEach(group.accounts) { QuotaAccountRow(account: $0) }
                    }
                }
                if !picture.unmetered.isEmpty {
                    Section {
                        Text("Ohne Kontingentfenster: \(picture.unmetered.joined(separator: ", "))")
                            .font(.footnote).foregroundStyle(Theme.secondary)
                            .accessibilityIdentifier("quota.unmetered")
                    }
                }
            }
            .signalList()
        } else {
            ContentUnavailableView(
                "Noch keine Kontingente", systemImage: "gauge.with.dots.needle.0percent",
                description: Text("Der Mac hat noch keine Kontingente gesendet."),
            )
        }
    }

    /// "Stand 13:21", with the day when it is not today.
    static func stand(_ date: Date) -> String {
        let time = Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        return String(localized: "Stand \(time)")
    }
}

/// One account: name, "in Benutzung", the deciding word, then one line per window.
struct QuotaAccountRow: View {
    let account: CompanionQuotaPicture.Account

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(account.name).font(.subheadline.weight(.bold)).foregroundStyle(Theme.paper).compactLine()
                if account.inUse {
                    Text("in Benutzung").font(.caption.weight(.semibold)).foregroundStyle(Theme.doneText)
                }
                Spacer(minLength: 4)
                Text(account.tight.verdict).font(.subheadline.weight(.heavy)).monospacedDigit()
                    .foregroundStyle(account.tight.tone == .free ? Theme.paper : account.tight.textTint)
            }
            .accessibilityElement(children: .combine)
            ForEach(Array(account.windows.enumerated()), id: \.offset) { _, window in
                QuotaWindowLine(window: window, siblings: account.windows.map(\.label))
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("quota.account.\(account.id)")
    }
}

/// "5 Std. ▬▬▬▭ 62 % frei · neu in 2 h"; VoiceOver reads the label and the percent.
/// The name column is as wide as the account's longest name ("Woche · Fable"), so every name stays
/// whole and the bars of one account start flush; at accessibility sizes the name sits above the bar.
struct QuotaWindowLine: View {
    let window: CompanionQuotaPicture.Window
    /// Every window name of the account, which sizes the shared name column.
    let siblings: [String]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                stacked
            } else {
                // A name too long for the row on a narrow phone moves above the bar instead of squeezing it.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        ZStack(alignment: .leading) {
                            ForEach(Array(siblings.enumerated()), id: \.offset) { name($0.element).hidden() }
                            name(window.label)
                        }
                        .fixedSize()
                        bar
                        share
                    }
                    stacked
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private func name(_ label: String) -> some View {
        Text(label).font(.caption.weight(.semibold)).foregroundStyle(Theme.secondary)
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 4) {
            name(window.label)
            HStack(spacing: 8) { bar; share }
        }
    }

    private var bar: some View {
        ProgressView(value: Double(window.percent), total: 100).tint(window.barTint)
            .frame(minWidth: 44, idealWidth: 44, maxWidth: .infinity)
            .accessibilityHidden(true)
    }

    private var share: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(window
                .tone == .out ? String(localized: "im Limit") : String(localized: "\(window.percent) % frei"))
                .font(.caption.weight(.semibold)).monospacedDigit()
                .foregroundStyle(window.tone == .free ? Theme.paper : window.textTint)
            if let reset = window.resetsIn {
                Text("neu in \(QuotaWindowLine.span(reset))").font(.caption2).foregroundStyle(Theme.secondary)
            }
        }
        .frame(minWidth: 84, alignment: .trailing)
    }

    private var accessibilityText: String {
        let share = window.tone == .out
            ? String(localized: "\(window.label): im Limit")
            : String(localized: "\(window.label): \(window.percent) Prozent frei")
        guard let reset = window.resetsIn else { return share }
        return share + ", " + String(localized: "neu in \(QuotaWindowLine.span(reset))")
    }

    /// The web's `span`: "45 min", "2 h 5 min", "3 Tg.".
    static func span(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds / 60))
        if minutes < 1 {
            return String(localized: "gerade eben")
        }
        if minutes < 60 {
            return String(localized: "\(minutes) min")
        }
        let hours = minutes / 60
        if hours < 24 {
            return minutes % 60 == 0
                ? String(localized: "\(hours) h") : String(localized: "\(hours) h \(minutes % 60) min")
        }
        return String(localized: "\(hours / 24) Tg.")
    }
}

extension CompanionQuotaPicture.Window {
    /// The account's word for its tightest window: never colour alone.
    var verdict: String {
        switch tone {
        case .out: String(localized: "im Limit")
        case .low: String(localized: "knapp · \(percent) %")
        case .free: String(localized: "\(percent) %")
        }
    }

    var barTint: Color {
        switch tone {
        case .out: Theme.action
        case .low: Theme.working
        case .free: Theme.done
        }
    }

    var textTint: Color {
        switch tone {
        case .out: Theme.actionText
        case .low: Theme.workingText
        case .free: Theme.doneText
        }
    }
}
