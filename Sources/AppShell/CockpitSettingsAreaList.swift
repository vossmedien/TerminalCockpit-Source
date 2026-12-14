import DesignSystem
import SwiftUI

/// The left column: search and the areas as rows, the chosen one raised like the sidebar's.
struct CockpitSettingsAreaList: View {
    @Binding var selection: CockpitSettingsArea
    @Binding var search: String
    let areas: [CockpitSettingsArea]
    var searchFocus: FocusState<Bool>.Binding

    private var matches: [CockpitSettingsArea] {
        areas.filter { $0.matches(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            TextField(String(localized: "Suchen", bundle: .main), text: $search)
                .textFieldStyle(.plain)
                .padding(.horizontal, CockpitSpacing.small).frame(minHeight: 30)
                .background(CockpitSignal.surfaceRaised, in: Capsule())
                .overlay { Capsule().strokeBorder(CockpitSignal.paper, lineWidth: searchFocus.wrappedValue ? 1.5 : 0) }
                .focused(searchFocus)
                .onSubmit { matches.first.map { selection = $0 } }
                .onChange(of: search) {
                    if let first = matches.first, !matches.contains(selection) {
                        selection = first
                    }
                }
                .accessibilityLabel(String(localized: "Einstellungen durchsuchen", bundle: .main))
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(matches) { area in
                        row(area)
                    }
                    if matches.isEmpty {
                        Text(String(localized: "Keine Treffer", bundle: .main))
                            .font(.callout).foregroundStyle(CockpitSignal.secondary)
                            .padding(.horizontal, CockpitSpacing.small).frame(minHeight: 32)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(CockpitSpacing.medium)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(CockpitSignal.surface)
    }

    private func row(_ area: CockpitSettingsArea) -> some View {
        Button { selection = area } label: {
            Label(area.title, systemImage: area.systemImage)
                .font(.callout.weight(selection == area ? .semibold : .regular))
                .foregroundStyle(CockpitSignal.paper)
                .padding(.horizontal, CockpitSpacing.small)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(.rect)
                .cockpitSignalSelection(selection == area)
        }
        .buttonStyle(CockpitRowButtonStyle(showsHover: selection != area))
        .accessibilityAddTraits(selection == area ? .isSelected : [])
    }
}
