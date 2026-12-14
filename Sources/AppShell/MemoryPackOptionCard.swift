import CoreDomain
import DesignSystem
import MemoryFeature
import SwiftUI

struct MemoryPackOptionCard: View {
    let option: MemoryPackOption
    @Binding var selection: MemoryPackConfiguration

    private var selected: Bool {
        selection == option.configuration
    }

    var body: some View {
        Button { selection = option.configuration } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol).font(.system(size: 17))
                    .foregroundStyle(selected ? CockpitSignal.paper : CockpitSignal.secondary)
                    .frame(width: 22).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.title).font(.subheadline.weight(.semibold)).foregroundStyle(CockpitSignal.paper)
                    Text(purpose).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(2)
                    Text(option.detail).font(.caption2)
                        .foregroundStyle(option.available ? CockpitSignal.secondary : CockpitSignal.info).lineLimit(2)
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? CockpitSignal.paper : CockpitSignal.secondary)
                    .accessibilityHidden(true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? CockpitSignal.surfaceRaised : CockpitSignal.surface,
                in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
            )
            .overlay(RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
                .strokeBorder(selected ? CockpitSignal.paper : CockpitSignal.stroke, lineWidth: selected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: CockpitSignal.rowRadius))
        }
        .buttonStyle(CockpitRowButtonStyle(showsHover: false))
        .disabled(!option.available)
        .accessibilityRepresentation {
            Toggle(option.title, isOn: Binding(
                get: { selected }, set: {
                    if $0 {
                        selection = option.configuration
                    }
                },
            ))
            .toggleStyle(.checkbox)
            .disabled(!option.available)
            .accessibilityHint(purpose + " " + option.detail)
            .accessibilityIdentifier("memory.pack.\(option.configuration.scope.rawValue)")
        }
    }

    private var symbol: String {
        switch option.configuration.scope {
        case .disabled: "brain"
        case .global: "globe"
        case .project: "folder"
        }
    }

    private var purpose: String {
        switch option.configuration.scope {
        case .disabled:
            String(localized: "Keine zusätzlichen Erinnerungsdateien freigeben.", bundle: .main)
        case .global:
            String(localized: "Vorhandenes Wissen aus anderen Projekten gezielt mitnutzen.", bundle: .main)
        case .project:
            String(localized: "Vorhandene Notizen und Erkenntnisse für dieses Projekt nutzen.", bundle: .main)
        }
    }
}
