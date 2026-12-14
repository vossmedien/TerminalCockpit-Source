import CompanionAPI
import QuickLook
import SwiftUI
import UIKit

extension View {
    func companionFileLinks(_ references: [CompanionFileReference]) -> some View {
        modifier(CompanionFileLinks(references: references))
    }
}

/// Keeps the presenting row and its expanded/history state in place while a native preview is open.
private struct CompanionFileLinks: ViewModifier {
    let references: [CompanionFileReference]
    @Environment(CompanionCommands.self) private var commands
    @State private var selected: CompanionFileReference?
    @State private var lease: CompanionFileLease?
    @State private var previewURL: URL?
    @State private var systemURL: FileSystemPresentation?
    @State private var errorMessage: String?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard CompanionFileLink.isLocal(url) else { return .systemAction }
                guard let reference = references.first(where: { $0.link == url.absoluteString }) else {
                    errorMessage = CompanionFileFailure.unavailable.localizedDescription
                    return .handled
                }
                selected = reference
                return .handled
            })
            .overlay(alignment: .topTrailing) {
                if selected != nil {
                    ProgressView("Datei wird geladen …").padding(8).background(.regularMaterial)
                }
            }
            .task(id: selected?.id) { await openSelected() }
            .task(id: lease?.id) { await validatePreview() }
            .quickLookPreview($previewURL)
            .sheet(item: $systemURL, onDismiss: close) { SystemFileOpening(url: $0.url) }
            .onChange(of: previewURL) { old, new in
                if old != nil, new == nil {
                    close()
                }
            }
            .onDisappear {
                selected = nil
                if previewURL == nil, systemURL == nil {
                    close()
                }
            }
            .alert("Datei konnte nicht geöffnet werden", isPresented: Binding(
                get: { errorMessage != nil }, set: {
                    if !$0 {
                        errorMessage = nil
                    }
                },
            )) { Button("OK", role: .cancel) {} } message: { Text(errorMessage ?? "") }
    }

    private func openSelected() async {
        guard let selected else { return }
        do {
            let opened = try await commands.openFile(selected)
            guard !Task.isCancelled else { opened.remove(); return }
            close()
            lease = opened
            let ext = opened.url.pathExtension.lowercased()
            if ["txt", "pdf", "png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff"].contains(ext) {
                previewURL = opened.url
            } else {
                systemURL = .init(url: opened.url)
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        self.selected = nil
    }

    private func validatePreview() async {
        guard let lease else { return }
        while !Task.isCancelled {
            do { try lease.validate(); try await Task.sleep(for: .seconds(1)) }
            catch is CancellationError { return }
            catch { close(); errorMessage = CompanionFileFailure.changed.localizedDescription; return }
        }
    }

    private func close() {
        previewURL = nil
        systemURL = nil
        lease?.remove()
        lease = nil
    }
}

private struct FileSystemPresentation: Identifiable {
    let id = UUID()
    let url: URL
}

private struct SystemFileOpening: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context _: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_: UIActivityViewController, context _: Context) {}
}
