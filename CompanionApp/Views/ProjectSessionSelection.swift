import CompanionAPI
import SwiftUI

/// The existing snapshot's UUID is the destination; handoff origins never hide another session.
struct ProjectSessionSelection: View {
    let sessions: [CompanionSessionSnapshot]
    let currentSessionID: UUID?
    let project: String?
    let select: (CompanionSessionSnapshot) -> Void

    private var members: [CompanionSessionSnapshot] {
        sessions.filter { project == nil || $0.group == project }
            .sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
    }

    @State private var showsSwitcher = false

    var body: some View {
        Group {
            if project != nil {
                // One project's few sessions fit a menu.
                Menu { choices(members) } label: { label(Text("\(members.count) Sessions")) }
            } else {
                // Across all projects the list is long: a sheet with a search instead of nested menus.
                Button { showsSwitcher = true } label: { label(Text("Session wechseln")) }
                    .sheet(isPresented: $showsSwitcher) {
                        SessionSwitcherSheet(sessions: members, currentSessionID: currentSessionID) {
                            showsSwitcher = false
                            select($0)
                        }
                        .presentationDetents([.medium, .large])
                    }
            }
        }
        .disabled(members.isEmpty)
        .accessibilityLabel(project.map { "Sessions in \($0) auswählen" } ?? "Projekt und Session auswählen")
        .accessibilityIdentifier("project.sessions." + (project ?? "all"))
    }

    private func label(_ title: Text) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "rectangle.stack")
            title
            Image(systemName: "chevron.down").font(.caption2)
        }.frame(minHeight: 44).contentShape(Rectangle())
    }

    private func choices(_ members: [CompanionSessionSnapshot]) -> some View {
        ForEach(members, id: \.sessionID) { session in
            Button { select(session) } label: {
                Label(
                    session.switchTitle,
                    systemImage: currentSessionID == session.sessionID ? "checkmark" : session.statusStyle.symbol,
                )
            }
            .accessibilityIdentifier("session.choose." + session.sessionID.uuidString)
        }
    }
}

/// Every project's sessions, grouped and searchable by project, title, provider or account.
struct SessionSwitcherSheet: View {
    let sessions: [CompanionSessionSnapshot]
    let currentSessionID: UUID?
    let select: (CompanionSessionSnapshot) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var matching: [CompanionSessionSnapshot] {
        sessions.filter {
            CompanionSearch.matches(query, in: [$0.group, $0.headline, $0.provider, $0.account ?? ""])
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(CompanionSessionSnapshot.orderedGroups(Set(matching.map(\.group))), id: \.self) { group in
                    Section(group) {
                        ForEach(matching.filter { $0.group == group }, id: \.sessionID) { session in
                            Button { select(session) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        SessionRow(session: session)
                                        // Parallel sessions can share title, model and status.
                                        Text(session.identityLine).font(.caption2.monospaced())
                                            .foregroundStyle(.secondary).lineLimit(1).padding(.leading, 44)
                                    }
                                    if currentSessionID == session.sessionID {
                                        Image(systemName: "checkmark").foregroundStyle(Theme.actionText)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("session.choose." + session.sessionID.uuidString)
                        }
                    }
                }
            }
            .overlay {
                if matching.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(
                text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Projekt oder Session",
            )
            .navigationTitle("Session wechseln")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Schließen") { dismiss() } } }
        }
    }
}

extension CompanionSessionSnapshot {
    /// "Titel · Claude · Account · 1A2B3C4D": unique even when two sessions share a title.
    var switchTitle: String {
        headline + " · " + identityLine
    }

    /// "Claude · Account · 1A2B3C4D": provider, account and short ID that tell parallel sessions apart.
    var identityLine: String {
        provider + " · " + (account.map { $0 + " · " } ?? "") + String(sessionID.uuidString.prefix(8))
    }
}

/// All transient actions belong to this one UUID. Changing the destination creates fresh state.
struct SessionDetailSelectionState {
    let sessionID: UUID
    /// Returning to the same UUID is a new selection, so an earlier photo load stays invalid.
    let generation = UUID()
    var draft = ""
    var drafts: [UUID: String] = [:]
    /// Only for the session on screen; a switch leaves it behind.
    var picture = ComposerPictureState.none
    var confirmation: PendingAction?
    var answering: CompanionQuestion?
    var showsGoal = false
    var sentInstruction: UUID?
    var scrollInstruction: UUID?

    mutating func select(_ target: UUID) {
        guard target != sessionID else { return }
        drafts[sessionID] = draft
        self = Self(sessionID: target, draft: drafts[target] ?? "", drafts: drafts)
    }

    mutating func setPicture(_ picture: ComposerPictureState, for target: UUID, generation: UUID) {
        guard sessionID == target, self.generation == generation else { return }
        self.picture = picture
    }

    mutating func didSend(_ commandID: UUID, action: PendingAction) {
        if action.action.sessionAction == .instructSession, let source = action.sessionID,
           drafts[source] == action.text {
            drafts[source] = nil
        }
        // A message goes out directly; only a card's own action can be replaced by a newer card.
        guard action.sessionID == sessionID, confirmation == nil || confirmation?.id == action.id else { return }
        if action.action.sessionAction == .instructSession, draft == action.text {
            draft = ""
        }
        if action.action.sessionAction == .instructSession, picture.jpeg == action.imageData {
            picture = .none
        }
        sentInstruction = commandID
    }
}
