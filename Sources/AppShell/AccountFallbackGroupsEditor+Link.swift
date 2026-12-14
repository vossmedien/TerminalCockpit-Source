import SwiftUI

/// "Wenn erschöpft, weiter in": the group whose members take over once no member of this one can.
extension AccountFallbackGroupsEditor {
    func linkPicker(_ group: Binding<CockpitAccountFallbackGroup>) -> some View {
        let others = groups.filter { $0.id != group.wrappedValue.id }
        return Picker(String(localized: "Wenn erschöpft, weiter in", bundle: .main), selection: group.linkedGroupID) {
            Text(String(localized: "Keine weitere Gruppe", bundle: .main)).tag(UUID?.none)
            ForEach(others) { other in
                Text(verbatim: other.enabled
                    ? memberSummary(other)
                    : memberSummary(other) + " · " + String(localized: "inaktiv", bundle: .main))
                    .tag(UUID?.some(other.id))
            }
        }
        .disabled(others.isEmpty)
        .onChange(of: group.wrappedValue.linkedGroupID) { clearFeedback() }
    }

    /// A removed group leaves no link behind that would point at nothing.
    func removeGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
        for index in groups.indices where groups[index].linkedGroupID == id {
            groups[index].linkedGroupID = nil
        }
        clearFeedback()
    }
}
