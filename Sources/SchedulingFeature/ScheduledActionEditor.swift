import AutomationDomain
import DesignSystem
import SwiftUI

public struct ScheduledActionEditor: View {
    @State private var draft: ScheduleDraft
    @State private var error: String?
    private let initial: ScheduledAction?
    private let targets: [ScheduledTargetOption]
    private let accounts: [ScheduledAccountOption]
    private let latestMailQuery: MailQuery?
    private let fixedMailReference: MailMessageReference?
    private let externalError: String?
    private let save: @MainActor (ScheduledAction) -> Void
    private let cancel: @MainActor () -> Void

    public init(
        initial: ScheduledAction? = nil, targets: [ScheduledTargetOption], preferredTarget: ScheduledTarget? = nil,
        mailSelection: ScheduledMailSelection? = nil, instruction: String? = nil,
        accounts: [ScheduledAccountOption] = [],
        latestMailQuery: MailQuery? = nil,
        externalError: String? = nil,
        save: @escaping @MainActor (ScheduledAction) -> Void, cancel: @escaping @MainActor () -> Void,
    ) {
        self.initial = initial
        self.targets = targets
        self.accounts = accounts
        self.latestMailQuery = latestMailQuery
        self.externalError = externalError
        if case let .message(reference) = mailSelection {
            fixedMailReference = reference
        } else {
            fixedMailReference = nil
        }
        self.save = save
        self.cancel = cancel
        var value = ScheduleDraft(action: initial, targets: targets, preferredTarget: preferredTarget)
        if let mailSelection {
            value.mailSelection = mailSelection
        }
        if let instruction {
            value.instruction = instruction
        }
        _draft = State(initialValue: value)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(initial == nil ? "Aktion planen" : "Plan bearbeiten").font(.title2.bold())
            Form {
                TextField(String(localized: "Titel", bundle: .main), text: $draft.title)
                Picker(String(localized: "Ziel", bundle: .main), selection: $draft.targetID) {
                    ForEach(targets) { Text($0.title).tag($0.id) }
                }
                Text("Auftrag", bundle: .main)
                TextEditor(text: $draft.instruction).frame(minHeight: 90)
                    .cockpitSignalTextField().accessibilityLabel(String(localized: "Geplanter Auftrag", bundle: .main))
                if let selection = draft.mailSelection {
                    mailSource(selection)
                }
                if let fixedMailReference, let latestMailQuery {
                    ScheduleMailModeFields(
                        selection: $draft.mailSelection,
                        reference: fixedMailReference,
                        query: latestMailQuery,
                    )
                }
                ScheduleExecutionFields(choice: $draft.execution, accounts: accounts)
                Picker(String(localized: "Wiederholung", bundle: .main), selection: $draft.kind) {
                    ForEach(ScheduleDraft.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                timeFields
                TextField(String(localized: "Zeitzone", bundle: .main), text: $draft.timeZoneID)
                Picker(String(localized: "Verpasster Termin", bundle: .main), selection: $draft.missedPolicy) {
                    ForEach(ScheduledAction.MissedPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Stepper(
                    "Zustellzeitfenster: \(draft.deliveryMinutes) Minuten",
                    value: $draft.deliveryMinutes,
                    in: 1 ... 1440,
                )
                Toggle(
                    String(localized: "Nach verifiziertem Ergebnis beenden", bundle: .main),
                    isOn: $draft.stopWhenVerified,
                )
                Toggle(String(localized: "Enddatum", bundle: .main), isOn: $draft.hasEnd)
                if draft.hasEnd {
                    DatePicker(String(localized: "Bis", bundle: .main), selection: $draft.end)
                }
                Toggle(String(localized: "Anzahl der Ausführungen begrenzen", bundle: .main), isOn: $draft.hasMaximum)
                if draft.hasMaximum {
                    Stepper(
                        "Maximal \(draft.maximumRuns) Ausführungen",
                        value: $draft.maximumRuns,
                        in: 1 ... 10000,
                    )
                }
                preview
            }.formStyle(.grouped)
            if let error = error ?? externalError {
                Text(error).foregroundStyle(CockpitSignal.actionText).textSelection(.enabled)
            }
            HStack {
                Text("Lokal bei laufendem Cockpit. Der Zeitplan bleibt unabhängig vom Anbieter.", bundle: .main)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main), action: cancel).keyboardShortcut(.cancelAction)
                Button(String(localized: "Speichern", bundle: .main)) {
                    do { try save(draft.action(initial: initial, targets: targets)) }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(targets.isEmpty)
            }
        }.padding(20).frame(minWidth: 560, idealWidth: 640, minHeight: 620)
    }

    @ViewBuilder
    private var timeFields: some View {
        DatePicker(
            draft.kind == .once ? String(localized: "Termin", bundle: .main) : String(
                localized: "Zeit",
                bundle: .main,
            ),
            selection: $draft.date,
            displayedComponents: [.once, .interval]
                .contains(draft.kind) ? [.date, .hourAndMinute] : [.hourAndMinute],
        ).environment(\.timeZone, TimeZone(identifier: draft.timeZoneID) ?? .gmt)
        if draft.kind == .interval {
            Stepper("Alle \(draft.intervalMinutes) Minuten", value: $draft.intervalMinutes, in: 1 ... 10080)
        }
        if draft.kind == .weekly {
            HStack {
                ForEach(1 ... 7, id: \.self) { day in
                    Toggle(Calendar.current.shortWeekdaySymbols[day - 1], isOn: Binding(
                        get: { draft.weekdays.contains(day) },
                        set: {
                            if $0 {
                                draft.weekdays.insert(day)
                            } else {
                                draft.weekdays.remove(day)
                            }
                        },
                    )).toggleStyle(.button)
                }
            }
        }
        if draft
            .kind == .monthly {
            Stepper("Am \(draft.monthDay). des Monats", value: $draft.monthDay, in: 1 ... 31)
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Nächste Termine", bundle: .main).font(.headline)
            ForEach(previewDates, id: \.self) { date in
                Text(date.formatted(date: .abbreviated, time: .shortened))
            }
            Text(
                """
                Fehlende Sommerzeit-Uhrzeiten laufen danach; doppelte einmal. Monatstage ohne Datum werden \
                übersprungen.
                """,
                bundle: .main,
            )
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var previewDates: [Date] {
        var cursor = Date()
        var dates: [Date] = []
        for _ in 0 ..< 3 {
            guard let date = try? draft.rule.next(after: cursor, timeZoneID: draft.timeZoneID) else { break }
            dates.append(date)
            cursor = date
        }
        return dates
    }

    private func mailSource(_ selection: ScheduledMailSelection) -> some View {
        Group {
            switch selection {
            case .message: Label(
                    String(localized: "Diese ausgewählte Mail später bearbeiten", bundle: .main),
                    systemImage: "envelope",
                )
            case .latest: Label(
                    String(localized: "Beim Termin die neueste passende Mail prüfen", bundle: .main),
                    systemImage: "envelope.badge",
                )
            }
        }.font(.callout)
    }
}
