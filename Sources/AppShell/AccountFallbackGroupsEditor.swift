import AccountFeature
import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OpenCodeAdapter
import SwiftUI

/// Switch groups over Codex and Claude accounts, in an order the user arranges. Each member keeps
/// its account's own reserve; saving writes the groups and every changed reserve.
struct AccountFallbackGroupsEditor: View {
    let accounts: [ManagedAccountProfile]
    let loadModels: (AccountID) async -> [RuntimeModelChoice]
    let setCodexReserve: (AccountID, Int?) async -> Bool
    @State var groups: [CockpitAccountFallbackGroup] = []
    @State private var catalogs: [AccountID: [RuntimeModelChoice]] = [:]
    /// Only reserves edited here; every other account shows and keeps its current stored value.
    @State private var reserves: [AccountID: Int] = [:]
    @State private var saving = false
    private static let feedbackKey = "groups"
    private static let savingText = String(localized: "Wechselgruppen werden gesichert …", bundle: .main)

    private var choices: [FallbackAccountChoice] {
        accounts.map { .init(id: $0.id, alias: $0.alias, provider: Self.providerName($0.usageProvider)) }
            + ClaudeAccountsController.shared.accounts.map { .init(id: $0.id, alias: $0.alias, provider: "Claude") }
            + OpenCodeAccountStore.load().map { .init(id: $0.id, alias: $0.alias, provider: "OpenCode") }
            + AntigravityAccountsController.shared.accounts.map {
                .init(id: $0.id, alias: $0.alias, provider: "Antigravity")
            }
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(
                    localized: """
                    Erreicht ein Account seine Reserve, wechseln die offenen und laufenden Sessions zum nächsten \
                    Account der Gruppe mit Kontingent; schon an der Wechselschwelle wechseln ruhende Sessions \
                    zwischen zwei Turns. Reihenfolge per Ziehen oder Kontextmenü ändern. Nur Accounts derselben \
                    aktiven Gruppe springen füreinander ein; mindestens zwei pro Gruppe. Ist keiner mehr frei, \
                    geht es in der verknüpften Gruppe weiter.
                    """,
                    bundle: .main,
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                ForEach($groups) { $group in
                    groupEditor($group)
                }
                .disabled(saving)
                HStack {
                    Button(String(localized: "Gruppe hinzufügen", bundle: .main)) {
                        groups.append(CockpitAccountFallbackGroup())
                        clearFeedback()
                    }
                    Spacer()
                    Button(String(localized: "Wechselgruppen sichern", bundle: .main)) { Task { await save() } }
                        .disabled(!canSave || saving)
                }
                AccountFeedbackLine(key: Self.feedbackKey, runningText: Self.savingText)
            }
            .padding(.vertical, 8)
        } label: {
            Label(
                String(localized: "Automatische Accountwechsel", bundle: .main),
                systemImage: "arrow.triangle.2.circlepath",
            )
            .font(.headline)
        }
        .padding(.vertical, 12)
        .onAppear { groups = CockpitAccountFallbackGroups.load() }
        .task {
            for choice in choices where !Task.isCancelled {
                catalogs[choice.id] = await loadModels(choice.id)
            }
        }
    }

    private func groupEditor(_ group: Binding<CockpitAccountFallbackGroup>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(memberSummary(group.wrappedValue)).font(.subheadline.weight(.semibold))
                Spacer()
                Button(role: .destructive) {
                    removeGroup(group.wrappedValue.id)
                } label: {
                    Label(String(localized: "Gruppe entfernen", bundle: .main), systemImage: "trash")
                }
                .labelStyle(.iconOnly)
                .accessibilityLabel(String(localized: "Wechselgruppe entfernen", bundle: .main))
            }
            Toggle(String(localized: "Automatischen Wechsel aktivieren", bundle: .main), isOn: group.enabled)
            Stepper(value: group.switchThresholdPercent, in: 0 ... 50, step: 5) {
                Text(group.wrappedValue.switchThresholdPercent == 0
                    ? String(localized: "Erst an Limit oder Reserve wechseln", bundle: .main)
                    : String(
                        localized: "Vorab wechseln bei \(group.wrappedValue.switchThresholdPercent) % Rest",
                        bundle: .main,
                    ))
            }
            .onChange(of: group.wrappedValue.switchThresholdPercent) { clearFeedback() }
            linkPicker(group)
            ForEach(group.wrappedValue.members) { member in
                AccountFallbackMemberRow(
                    group: group, member: member, account: choices.first { $0.id == member.accountID },
                    models: catalogs[member.accountID] ?? [], reserve: reserveBinding(member.accountID),
                    changed: { clearFeedback() },
                )
            }
            addMemberMenu(group)
            if group.wrappedValue.members.count < 2 {
                Text(String(localized: "Mindestens zwei Accounts auswählen.", bundle: .main))
                    .font(.caption).foregroundStyle(CockpitSignal.info)
            }
        }
        .padding(10)
        .background(CockpitSignal.surfaceRaised, in: Self.groupShape)
    }

    private static let groupShape = RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)

    /// An edit makes the last save result stale.
    func clearFeedback() {
        AccountFeedback.shared.report(Self.feedbackKey, nil)
    }

    private func addMemberMenu(_ group: Binding<CockpitAccountFallbackGroup>) -> some View {
        let available = choices.filter { choice in !group.wrappedValue.accountIDs.contains(choice.id) }
        return Menu(String(localized: "Account hinzufügen", bundle: .main)) {
            ForEach(available) { choice in
                Button {
                    group.wrappedValue.members.append(.init(accountID: choice.id))
                    clearFeedback()
                } label: {
                    Text(verbatim: "\(choice.alias) · \(choice.provider)")
                }
            }
        }
        .disabled(available.isEmpty)
        .fixedSize()
    }

    private func reserveBinding(_ id: AccountID) -> Binding<Int> {
        Binding(get: { reserves[id] ?? storedReserve(id) }, set: { reserves[id] = $0 })
    }

    private func storedReserve(_ id: AccountID) -> Int {
        if let claude = ClaudeAccountsController.shared.account(id) {
            return claude.workReservePercent ?? 0
        }
        if let openCode = OpenCodeAccountsController.shared.account(id) {
            return openCode.workReservePercent ?? 0
        }
        if let antigravity = AntigravityAccountsController.shared.account(id) {
            return antigravity.workReservePercent ?? 0
        }
        return accounts.first { $0.id == id }?.workReservePercent ?? 0
    }

    func memberSummary(_ group: CockpitAccountFallbackGroup) -> String {
        let names = group.accountIDs.compactMap { id in choices.first(where: { $0.id == id })?.alias }
        return names.isEmpty
            ? String(localized: "Neue Wechselgruppe", bundle: .main)
            : names.joined(separator: " → ")
    }

    private var canSave: Bool {
        let knownIDs = Set(choices.map(\.id))
        return CockpitAccountFallbackGroups.isValid(groups)
            && groups.allSatisfy { Set($0.accountIDs).isSubset(of: knownIDs) }
    }

    /// Reserves first: a group must not start switching on a threshold that was never stored.
    private func save() async {
        saving = true
        defer { saving = false }
        await AccountFeedback.shared.run(Self.feedbackKey) { await storeGroups() }
    }

    private func storeGroups() async -> AccountFeedbackResult {
        let retry = String(localized: "Erneut „Wechselgruppen sichern“.", bundle: .main)
        for (id, percent) in reserves where percent != storedReserve(id) {
            let value = percent == 0 ? nil : percent
            let stored: Bool = if ClaudeAccountsController.shared.account(id) != nil {
                ClaudeAccountsController.shared.setWorkReserve(id, percent: value)
            } else if OpenCodeAccountsController.shared.account(id) != nil {
                OpenCodeAccountsController.shared.setWorkReserve(id, percent: value)
            } else if AntigravityAccountsController.shared.account(id) != nil {
                AntigravityAccountsController.shared.setWorkReserve(id, percent: value)
            } else {
                await setCodexReserve(id, value)
            }
            guard stored else {
                return .failure(
                    String(localized: "Reserve konnte nicht gespeichert werden.", bundle: .main), next: retry,
                    check: false,
                )
            }
            // A value changed again while this one was written stays as the next draft.
            if reserves[id] == percent {
                reserves[id] = nil
            }
        }
        return CockpitAccountFallbackGroups.save(groups)
            ? .success(String(localized: "Wechselgruppen wurden gespeichert.", bundle: .main), check: false)
            : .failure(
                String(localized: "Wechselgruppen konnten nicht gespeichert werden.", bundle: .main), next: retry,
                check: false,
            )
    }

    private static func providerName(_ provider: AccountUsageProvider?) -> String {
        switch provider ?? .codex {
        case .codex: "OpenAI"
        case .deepseek: "DeepSeek"
        case .xai: "xAI"
        }
    }
}
