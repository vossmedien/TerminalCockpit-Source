import CompanionAPI
import SwiftUI

/// The one way in, above the tabs: who it goes to, the words so far, and speech. The bar itself
/// takes no keyboard; the writing sheet opens with the field ready.
struct ComposerAccessory: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(ComposerState.self) private var composer
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HStack(spacing: 8) {
            recipientChip
            if placement != .inline {
                Button { composer.openSheet() } label: {
                    Text(preview).font(.body).foregroundStyle(composer.draft.isEmpty ? Theme.secondary : Theme.paper)
                        .lineLimit(1).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Nachricht an \(sync.name(of: composer.recipient)) schreiben")
                .accessibilityIdentifier("composer.bar")
            } else {
                Spacer(minLength: 0)
            }
            Button { composer.openDictation() } label: {
                Image(systemName: "mic.fill").font(.headline).fixedSymbol().foregroundStyle(Theme.onColor)
                    .frame(width: 40, height: 40).background(Circle().fill(Theme.action))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Diktieren an \(sync.name(of: composer.recipient))")
            .accessibilityIdentifier("composer.mic")
        }
        .padding(.leading, 6).padding(.trailing, 4)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .animation(.easeOut(duration: 0.28), value: composer.recipient)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                composer.refreshRecipient()
            }
        }
    }

    private var preview: String {
        composer.draft.isEmpty ? String(localized: "Nachricht …") : composer.draft
    }

    private var recipientChip: some View {
        Button { composer.openSheet() } label: {
            HStack(spacing: 4) {
                Text(verbatim: sync.name(of: composer.recipient)).font(.signal(.subheadline, .heavy)).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.heavy))
            }
            .foregroundStyle(sync.onFill(of: composer.recipient))
            .padding(.horizontal, 12).frame(minHeight: 40)
            .background(Capsule().fill(sync.fill(of: composer.recipient)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: 170, alignment: .leading)
        .accessibilityLabel("Empfänger \(sync.name(of: composer.recipient)), ändern")
        .accessibilityIdentifier("composer.recipient")
    }
}

/// Chips for the sheet and the dictation panel: the current recipient, the orchestrator, then the
/// projects by name; a search covers any list too long for a row.
struct RecipientChips: View {
    let selection: CompanionRecipient
    let foreground: Color
    let fill: Color
    let select: (CompanionRecipient) -> Void
    @Environment(CompanionSync.self) private var sync
    @State private var showsSearch = false

    private var recipients: [CompanionRecipient] {
        let projects = (sync.orchestrator?.projects ?? [])
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            .map { CompanionRecipient.lead($0.id) }
        return ([selection, .orchestrator] + projects).reduce(into: []) { list, entry in
            if !list.contains(entry) {
                list.append(entry)
            }
        }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(recipients) { chip($0) }
                Button { showsSearch = true } label: {
                    Image(systemName: "magnifyingglass").font(.subheadline.weight(.bold)).fixedSymbol()
                        .foregroundStyle(foreground).frame(width: 44, height: 44)
                        .background(Circle().fill(foreground.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Alle Empfänger suchen")
            }
        }
        .scrollClipDisabled()
        .sheet(isPresented: $showsSearch) {
            RecipientSearchSheet { recipient in
                showsSearch = false
                select(recipient)
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func chip(_ recipient: CompanionRecipient) -> some View {
        let isSelected = recipient == selection
        return Button { select(recipient) } label: {
            HStack(spacing: 7) {
                Circle().fill(sync.fill(of: recipient)).frame(width: 12, height: 12)
                    .overlay(Circle().strokeBorder(foreground.opacity(0.4)))
                Text(verbatim: sync.name(of: recipient)).font(.signal(.subheadline, .heavy)).lineLimit(1)
            }
            .foregroundStyle(isSelected ? fill : foreground)
            .padding(.horizontal, 14).frame(minHeight: 44)
            .background(Capsule().fill(isSelected ? foreground : foreground.opacity(0.14)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel("Empfänger \(sync.name(of: recipient))")
        .accessibilityIdentifier("composer.chip." + recipient.id)
    }
}

/// Every recipient, findable by name.
struct RecipientSearchSheet: View {
    let select: (CompanionRecipient) -> Void
    @Environment(CompanionSync.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var matching: [CompanionRecipient] {
        let projects = (sync.orchestrator?.projects ?? [])
            .filter { CompanionSearch.matches(query, in: [$0.title]) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            .map { CompanionRecipient.lead($0.id) }
        let orchestrator = CompanionSearch.matches(query, in: [String(localized: "Orchestrator")])
        return (orchestrator ? [.orchestrator] : []) + projects
    }

    var body: some View {
        NavigationStack {
            List(matching) { recipient in
                Button { select(recipient) } label: {
                    HStack(spacing: 12) {
                        Circle().fill(sync.fill(of: recipient)).frame(width: 14, height: 14)
                        Text(verbatim: sync.name(of: recipient)).foregroundStyle(Theme.paper)
                    }
                    .frame(minHeight: 44)
                }
                .listRowBackground(Theme.surface)
            }
            .signalList()
            .overlay {
                if matching.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Empfänger")
            .navigationTitle("Empfänger")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Schließen") { dismiss() } } }
        }
    }
}
