import AppKit
import CockpitInboxFeature
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Pictures and files for a text composer go into the draft as their paths, exactly like a drop on a
/// tile. Every provider (Claude, Codex, DeepSeek) opens a file by its path, so nothing here depends on
/// one CLI's attachment format (ADR 0025).
enum ComposerAttachmentText {
    /// The draft with the shell-quoted paths appended, or nil when the paths are refused (too many,
    /// control characters, not file URLs) and the draft stays as it is.
    static func appending(_ urls: [URL], to draft: String) -> String? {
        guard let paths = TerminalFileDropPayload.text(for: urls) else { return nil }
        guard let last = draft.last else { return paths }
        return draft + (last.isWhitespace ? "" : " ") + paths
    }
}

/// Paste and drop share one lock; sending stays held until every preparation has inserted its paths.
@MainActor @Observable
final class ComposerAttachmentPreparation {
    private(set) var pendingCount = 0

    var isAttaching: Bool {
        pendingCount > 0
    }

    func begin() {
        pendingCount += 1
    }

    func finish() {
        pendingCount -= 1
    }
}

/// Picks a picture from disk or the clipboard for a composer. Clipboard pictures are cached as PNG
/// first, like dropped image data.
struct ComposerAttachMenu: View {
    /// Shares clipboard and drop preparations with the composer's send guard.
    let preparation: ComposerAttachmentPreparation
    let insert: ([URL]) -> Void
    @State private var importing = false

    var body: some View {
        Menu {
            Button(String(localized: "Bild auswählen …", bundle: .main), systemImage: "photo.on.rectangle") {
                importing = true
            }
            Button(String(localized: "Bild aus der Zwischenablage", bundle: .main), systemImage: "doc.on.clipboard") {
                paste()
            }
        } label: {
            Image(systemName: "photo").font(.body).frame(width: 30, height: 30)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(String(localized: "Bild anhängen: Der Pfad kommt in die Nachricht", bundle: .main))
        .accessibilityLabel(String(localized: "Bild anhängen", bundle: .main))
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image], allowsMultipleSelection: true) {
            if case let .success(urls) = $0, !urls.isEmpty {
                insert(urls)
            }
        }
    }

    private func paste() {
        let board = NSPasteboard.general
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        if let files, !files.isEmpty {
            insert(files)
            return
        }
        guard let data = board.data(forType: .png) ?? board.data(forType: .tiff) else {
            NSSound.beep()
            return
        }
        preparation.begin()
        Task {
            defer { preparation.finish() }
            if let file = await TerminalImageDropStore.store(data) {
                insert([file])
            } else {
                NSSound.beep()
            }
        }
    }
}

/// Accepts dropped files and image data on a composer and hands their paths to it.
struct ComposerFileDropModifier: ViewModifier {
    var isEnabled = true
    /// Shares clipboard and drop preparations with the composer's send guard.
    let preparation: ComposerAttachmentPreparation
    let insert: ([URL]) -> Void
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.fileURL, .image], isTargeted: $isTargeted) { providers in
                guard isEnabled, !providers.isEmpty else { return false }
                preparation.begin()
                TerminalDropCollector { urls in
                    defer { preparation.finish() }
                    insert(urls)
                }.load(providers)
                return true
            }
            .overlay {
                if isTargeted, isEnabled {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func composerFileDrop(
        isEnabled: Bool = true, preparation: ComposerAttachmentPreparation, insert: @escaping ([URL]) -> Void,
    ) -> some View {
        modifier(ComposerFileDropModifier(isEnabled: isEnabled, preparation: preparation, insert: insert))
    }
}
