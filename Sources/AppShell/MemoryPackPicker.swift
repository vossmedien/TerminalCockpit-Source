import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import MemoryFeature
import SwiftUI

struct MemoryPackPicker: View {
    @Binding var selection: MemoryPackConfiguration
    let projectPath: String
    let accountID: AccountID
    let requiresCrossAccountAcknowledgement: Bool
    @Binding var acknowledgesCrossAccountUse: Bool
    @State private var options = [MemoryPackOption]()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if options.isEmpty {
                ProgressView(String(localized: "Memory Packs werden lokal geprüft …", bundle: .main))
                    .accessibilityLabel(String(localized: "Memory Packs werden lokal geprüft", bundle: .main))
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(options, id: \.configuration) { option in
                                MemoryPackOptionCard(option: option, selection: $selection)
                                    .id(option.configuration)
                            }
                        }
                    }
                    .frame(height: min(CGFloat(options.count) * 74, 224))
                    .onAppear { scroll.scrollTo(selection, anchor: .center) }
                }
            }
            if selection.isEnabled, let root = selection.approvedRootPath {
                VStack(alignment: .leading, spacing: 3) {
                    Label(String(localized: "Ausgewählter Ordner · nur lesend", bundle: .main), systemImage: "lock.doc")
                        .font(.caption.weight(.medium))
                    Text(root).font(.caption.monospaced())
                        .lineLimit(2).truncationMode(.middle).help(root).copyableText(root)
                }
                .foregroundStyle(CockpitSignal.secondary)
            }
            Text(String(
                localized: "Keine automatische Erzeugung. Sessionverlauf und Projektanweisungen sind unabhängig davon.",
                bundle: .main,
            ))
            .font(.caption)
            .foregroundStyle(CockpitSignal.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if showsCrossAccountWarning {
                Label(
                    String(
                        localized:
                        "Dieses private Pack gehört zu einem anderen Accountkontext. Inhalte können in Antworten ",
                        bundle: .main,
                    )
                        + String(localized: "des aktuellen Accounts einfließen.", bundle: .main),
                    systemImage: "person.crop.circle.badge.exclamationmark",
                )
                .font(.callout)
                .foregroundStyle(CockpitSignal.actionText)
                if requiresCrossAccountAcknowledgement {
                    Toggle(
                        String(localized: "Accountübergreifende Nutzung bewusst erlauben", bundle: .main),
                        isOn: $acknowledgesCrossAccountUse,
                    )
                }
            }
        }
        .onChange(of: selection) {
            if !showsCrossAccountWarning {
                acknowledgesCrossAccountUse = false
            }
        }
        .task(id: optionsRequest) {
            let loadedOptions = await MemoryPackOptionsLoader.load(optionsRequest)
            guard !Task.isCancelled else { return }
            options = loadedOptions
        }
    }
}

private extension MemoryPackPicker {
    var showsCrossAccountWarning: Bool {
        selection.crossesAccountBoundary(sessionAccountID: accountID)
    }

    var optionsRequest: MemoryPackOptionsRequest {
        MemoryPackOptionsRequest(
            projectPath: projectPath,
            accountID: accountID,
            selection: selection,
        )
    }
}
