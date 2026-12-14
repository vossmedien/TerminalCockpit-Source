import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

/// A list of chats like Codex has, apart from the projects: open chats first, closed ones under a
/// collapsed "Ältere Chats" until the user deletes them.
struct SidebarChatsSection: View {
    static let olderGroup = "chats.older"
    let chats: SidebarChats
    let mode: SidebarPresentationMode
    let query: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let focusedChatID: SessionID?
    @State private var renaming: WorkspaceSession?
    @State private var newTitle = ""
    @State private var deleting: WorkspaceSession?
    private let organizer = CockpitSidebarOrganizer.shared

    var body: some View {
        let matches = chats.chats.filter { matches($0.session.session) }
        let open = matches.filter(\.isOpen)
        let older = matches.filter { !$0.isOpen }
        if query.trimmingCharacters(in: .whitespaces).isEmpty || !matches.isEmpty {
            header.modifier(dialogs)
            ForEach(open) { row($0) }
            if mode == .expanded, !older.isEmpty {
                let expanded = organizer.isExpanded(Self.olderGroup)
                SidebarGroupHeader(
                    title: String(localized: "Ältere Chats", bundle: .main), count: older.count, isExpanded: expanded,
                ) {
                    withAnimation(CockpitMotion.standard(reduceMotion: reduceMotion)) {
                        organizer.toggleGroup(Self.olderGroup)
                    }
                }
                if expanded {
                    ForEach(older) { row($0) }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            if mode == .expanded {
                SidebarSectionTitle(title: String(localized: "Chats", bundle: .main))
                Spacer(minLength: 0)
            }
            Button(action: chats.newChat) {
                Label(String(localized: "Neuer Chat", bundle: .main), systemImage: "plus.bubble")
                    .labelStyle(.iconOnly)
                    .frame(maxWidth: mode == .expanded ? nil : .infinity, minHeight: 24)
                    .contentShape(.rect)
            }
            .buttonStyle(CockpitRowButtonStyle())
            .foregroundStyle(CockpitSignal.secondary)
            .padding(.top, mode == .expanded ? CockpitSpacing.small : 0)
            .padding(.trailing, CockpitSpacing.small)
            .help(String(localized: "Neuer Chat", bundle: .main))
        }
    }

    private func row(_ chat: SidebarChat) -> some View {
        let unread = CockpitSessionResults.shared.entry(for: chat.session.id) != nil
        return Button { chats.open(chat.session) } label: {
            HStack(spacing: CockpitSpacing.medium) {
                chatIcon(chat, unread: unread)
                if mode == .expanded {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: chat.session.session).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                        HStack(spacing: 5) {
                            if chat.isOpen {
                                SessionStatusMark(status: chat.status, size: 9).sessionFinishGlow(chat.status)
                            }
                            if unread {
                                SessionUnreadResultDot(size: 6)
                            }
                            Text(verbatim: chat.isOpen ? "\(chat.status.shortTitle) · \(chat.provider)" : chat.provider)
                                .font(.caption2.weight(.medium)).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .padding(.horizontal, CockpitSpacing.small)
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .cockpitSignalSelection(focusedChatID == chat.id)
        .help(helpText(chat))
        .accessibilityLabel(accessibilityText(chat))
        .accessibilityAddTraits(focusedChatID == chat.id ? .isSelected : [])
        .contextMenu { menu(chat) }
    }

    private func chatIcon(_ chat: SidebarChat, unread: Bool) -> some View {
        Image(systemName: chat.isOpen ? "bubble.left.fill" : "bubble.left")
            .frame(width: 18)
            .foregroundStyle(chat.isOpen ? CockpitSignal.paper : CockpitSignal.secondary)
            .overlay(alignment: .topTrailing) {
                if mode != .expanded, chat.isOpen, chat.status != .stopped {
                    SessionStatusMark(status: chat.status, size: 9).offset(x: 6, y: -5)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if mode != .expanded, unread {
                    SessionUnreadResultDot(size: 6).offset(x: 6, y: 5)
                }
            }
    }

    @ViewBuilder
    private func menu(_ chat: SidebarChat) -> some View {
        Button("Umbenennen", systemImage: "pencil") {
            newTitle = chat.session.session
            renaming = chat.session
        }
        if chat.isOpen {
            Button("Schließen", systemImage: "xmark") { chats.close(chat.session) }
        }
        Button("Ordner im Finder zeigen", systemImage: "finder") { chats.reveal(chat.session) }
        Divider()
        Button("Löschen …", systemImage: "trash", role: .destructive) { deleting = chat.session }
    }

    private var dialogs: SidebarChatDialogs {
        SidebarChatDialogs(
            renaming: $renaming, newTitle: $newTitle, deleting: $deleting,
            rename: chats.rename, delete: chats.delete,
        )
    }

    private func helpText(_ chat: SidebarChat) -> String {
        let unread = CockpitSessionResults.shared.label(for: chat.session.id)
        return "\(chat.session.session) · \(chat.provider)\n\(chat.session.path)"
            + (unread.map { "\n\($0)" } ?? "")
    }

    private func accessibilityText(_ chat: SidebarChat) -> String {
        let unread = CockpitSessionResults.shared.label(for: chat.session.id)
        return "\(chat.session.session), \(chat.isOpen ? chat.status.title : chat.provider)"
            + (unread.map { ", \($0)" } ?? "")
    }

    /// Every word of the filter appears in the title, ignoring case and accents.
    private func matches(_ title: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy {
            title.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

/// Renaming a chat and the confirmation before deleting it; the folder goes only on the second choice.
private struct SidebarChatDialogs: ViewModifier {
    @Binding var renaming: WorkspaceSession?
    @Binding var newTitle: String
    @Binding var deleting: WorkspaceSession?
    let rename: (WorkspaceSession, String) -> Void
    let delete: (WorkspaceSession, Bool) -> Void

    func body(content: Content) -> some View {
        content
            .alert(String(localized: "Umbenennen", bundle: .main), isPresented: isPresent($renaming)) {
                TextField(String(localized: "Titel", bundle: .main), text: $newTitle)
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { renaming = nil }
                Button(String(localized: "Umbenennen", bundle: .main)) {
                    if let chat = renaming {
                        rename(chat, newTitle)
                    }
                    renaming = nil
                }
            }
            .confirmationDialog(
                String(localized: "Chat löschen?", bundle: .main), isPresented: isPresent($deleting),
                titleVisibility: .visible, presenting: deleting,
            ) { chat in
                Button(String(localized: "Aus der Liste entfernen", bundle: .main), role: .destructive) {
                    delete(chat, false)
                }
                Button(String(localized: "Auch Ordner in den Papierkorb", bundle: .main), role: .destructive) {
                    delete(chat, true)
                }
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) {}
            } message: { chat in
                Text(String(localized: "„\(chat.session)“ endet und verschwindet aus der Liste.", bundle: .main)
                    + " " + String(
                        localized: "Sein Ordner bleibt, außer du legst ihn in den Papierkorb.",
                        bundle: .main,
                    ))
            }
    }

    private func isPresent(_ item: Binding<WorkspaceSession?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: {
            if !$0 {
                item.wrappedValue = nil
            }
        })
    }
}
