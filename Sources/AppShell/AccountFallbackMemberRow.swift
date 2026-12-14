import CoreDomain
import DesignSystem
import SwiftUI

/// An account a switch group can hold: a Codex profile or a Claude Code account.
struct FallbackAccountChoice: Identifiable, Equatable {
    let id: AccountID
    let alias: String
    let provider: String
}

/// One member in its place: drag it onto another row, or move it with the context menu or the
/// accessibility actions. Reserve is the account's own; model and effort default to automatic.
struct AccountFallbackMemberRow: View {
    @Binding var group: CockpitAccountFallbackGroup
    let member: CockpitAccountFallbackMember
    let account: FallbackAccountChoice?
    let models: [RuntimeModelChoice]
    @Binding var reserve: Int
    let changed: () -> Void

    private var name: String {
        account?.alias ?? String(localized: "Nicht verfügbarer Account", bundle: .main)
    }

    private var position: Int {
        group.members.firstIndex { $0.accountID == member.accountID } ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: "\(position + 1).").monospacedDigit().foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.subheadline.weight(.medium))
                    if let provider = account?.provider {
                        Text(verbatim: provider).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Stepper(value: $reserve, in: 0 ... 100, step: 5) {
                    Text(reserve == 0
                        ? String(localized: "Ohne Reserve", bundle: .main)
                        : String(localized: "Reserve \(reserve) %", bundle: .main))
                        .font(.caption).monospacedDigit()
                }
                .onChange(of: reserve) { changed() }
                .accessibilityLabel(String(localized: "Reserve für \(name)", bundle: .main))
                Button(role: .destructive) { remove() } label: {
                    Image(systemName: "minus.circle").foregroundStyle(CockpitSignal.actionText)
                }
                .buttonStyle(CockpitIconButtonStyle())
                .help(String(localized: "Aus der Wechselgruppe entfernen", bundle: .main))
                .accessibilityLabel(String(localized: "\(name) aus der Gruppe entfernen", bundle: .main))
            }
            modelPickers.padding(.leading, 44)
        }
        .padding(8)
        .background(
            CockpitSignal.surface,
            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
        )
        .contentShape(Rectangle())
        .draggable(member.accountID.rawValue.uuidString)
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let uuid = UUID(uuidString: raw) else { return false }
            group.move(AccountID(rawValue: uuid), to: member.accountID)
            changed()
            return true
        }
        .contextMenu {
            Button(String(localized: "Nach oben", bundle: .main)) { move(by: -1) }.disabled(position == 0)
            Button(String(localized: "Nach unten", bundle: .main)) { move(by: 1) }
                .disabled(position == group.members.count - 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: String(localized: "Nach oben", bundle: .main)) { move(by: -1) }
        .accessibilityAction(named: String(localized: "Nach unten", bundle: .main)) { move(by: 1) }
    }

    private var modelPickers: some View {
        let selected = member.model ?? ""
        let efforts = models.first { $0.id == selected }?.efforts ?? member.reasoningEffort.map { [$0] } ?? []
        return HStack {
            Picker(String(localized: "Modell", bundle: .main), selection: Binding(get: { selected }, set: { id in
                let choice = models.first { $0.id == id }
                update(model: id, effort: choice.flatMap { choice in
                    member.reasoningEffort.flatMap { choice.efforts.contains($0) ? $0 : nil }
                        ?? choice.defaultEffort ?? choice.efforts.first
                })
            })) {
                Text(String(localized: "Automatisch", bundle: .main)).tag("")
                if !selected.isEmpty, !models.contains(where: { $0.id == selected }) {
                    Text(verbatim: selected).tag(selected)
                }
                ForEach(models) { Text($0.title).tag($0.id) }
            }
            if !selected.isEmpty {
                Picker(String(localized: "Reasoning", bundle: .main), selection: Binding(
                    get: { member.reasoningEffort ?? "" },
                    set: { update(model: selected, effort: $0) },
                )) {
                    ForEach(efforts, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            }
        }
    }

    private func update(model: String, effort: String?) {
        guard let index = group.members.firstIndex(where: { $0.accountID == member.accountID }) else { return }
        group.members[index] = model.isEmpty
            ? .init(accountID: member.accountID)
            : .init(accountID: member.accountID, model: model, reasoningEffort: effort)
        changed()
    }

    private func move(by offset: Int) {
        group.move(member.accountID, by: offset)
        changed()
    }

    private func remove() {
        group.members.removeAll { $0.accountID == member.accountID }
        changed()
    }
}
