import AutomationDomain
import DesignSystem
import SwiftUI

/// The mail search as one capsule row (board `Automatik`): mail program, account and mailbox as menu
/// capsules, the sender field and "Suchen"; subject and the field hint sit behind "Erweitert", which
/// stays marked while a subject filters.
struct MailboxFilterBar: View {
    @ObservedObject var controller: MailboxController
    @State private var showsAdvanced = false

    private static let senderHint = String(
        localized: "Gesucht wird im gespeicherten Absenderfeld; ein Kontaktname ist dort nicht immer enthalten.",
        bundle: .main,
    )

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            HStack(spacing: CockpitSpacing.small - 2) {
                sourceMenu
                accountMenu
                mailboxMenu
                field(String(localized: "Absender", bundle: .main), text: $controller.sender)
                Button(String(localized: "Suchen", bundle: .main)) { controller.search() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .disabled(controller.selectedSourceID == nil)
                Button(String(localized: "Erweitert", bundle: .main)) { showsAdvanced.toggle() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: isAdvancedMarked))
                    .accessibilityAddTraits(showsAdvanced ? [.isSelected] : [])
            }
            if showsAdvanced {
                HStack(spacing: CockpitSpacing.small - 2) {
                    field(String(localized: "Betreff", bundle: .main), text: $controller.subject)
                }
                Text(Self.senderHint)
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    private var isAdvancedMarked: Bool {
        showsAdvanced || !controller.subject.isEmpty
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text)
            .textFieldStyle(.plain)
            .onSubmit(submit)
            .padding(.horizontal, CockpitSpacing.medium)
            .frame(minWidth: 120, maxWidth: 220, minHeight: CockpitLayout.minimumInteractiveSize)
            .background(Capsule().fill(CockpitSignal.surfaceRaised))
            .accessibilityLabel(title)
    }

    private func submit() {
        guard controller.selectedSourceID != nil else { return }
        controller.search()
    }

    private var sourceMenu: some View {
        let selected = controller.programs.first { $0.id == controller.selectedSourceID }
        let label = String(localized: "Mailprogramm", bundle: .main)
        return menu(selected?.displayName ?? label, label: label, isSet: selected != nil) {
            ForEach(controller.programs) { source in
                Button(source.displayName) { controller.selectSource(source.id) }
            }
        }
    }

    private var accountMenu: some View {
        let accounts = controller.catalog?.accounts ?? []
        let selected = accounts.first { $0.id == controller.selectedAccountID }
        return menu(
            selected?.name ?? String(localized: "Alle Konten", bundle: .main),
            label: String(localized: "Konto", bundle: .main),
            isSet: selected != nil,
        ) {
            Button(String(localized: "Alle Konten", bundle: .main)) { controller.selectAccount(nil) }
            ForEach(accounts) { account in
                Button(account.name) { controller.selectAccount(account.id) }
            }
        }
        .disabled(controller.catalog == nil)
    }

    private var mailboxMenu: some View {
        let boxes = (controller.catalog?.mailboxes ?? [])
            .filter { controller.selectedAccountID == nil || $0.accountID == controller.selectedAccountID }
        let selected = boxes.first { $0.id == controller.selectedMailboxID }
        let title = selected?.path.joined(separator: " › ") ?? String(localized: "Alle Postfächer", bundle: .main)
        return menu(title, label: String(localized: "Postfach", bundle: .main), isSet: selected != nil) {
            Button(String(localized: "Alle Postfächer", bundle: .main)) { controller.selectMailbox(nil) }
            ForEach(boxes) { box in
                Button(box.path.joined(separator: " › ")) { controller.selectMailbox(box.id) }
            }
        }
        .disabled(controller.catalog == nil)
    }

    private func menu(
        _ title: String, label: String, isSet: Bool, @ViewBuilder items: () -> some View,
    ) -> some View {
        Menu {
            items()
        } label: {
            Text(verbatim: title).lineLimit(1)
        }
        .menuStyle(.button)
        .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: isSet))
        .fixedSize()
        .accessibilityLabel(label)
        .accessibilityValue(title)
    }
}
