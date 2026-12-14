import CockpitInboxFeature
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

struct TerminalFileDropModifier: ViewModifier {
    let runtime: WorkspaceSessionRuntime?
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.fileURL, .image], isTargeted: $isTargeted) { providers in
                guard let runtime, runtime.lifecycle.isRunning, !providers.isEmpty else { return false }
                TerminalDropCollector { _ = runtime.insertDroppedFilePaths($0) }.load(providers)
                return true
            }
            .overlay {
                if isTargeted {
                    RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Loads dropped items as Sendable values (file URLs, image data) and delivers all paths at once:
/// into a terminal or into a composer's draft.
@MainActor
final class TerminalDropCollector {
    private enum Item {
        case file(URL)
        case image(Data)
    }

    private let deliver: ([URL]) -> Void
    private var pending = 0
    private var items: [Item] = []

    init(deliver: @escaping ([URL]) -> Void) {
        self.deliver = deliver
    }

    func load(_ providers: [NSItemProvider]) {
        for provider in providers.prefix(32) {
            let hasImage = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            let loadImage: @MainActor @Sendable () -> Void = {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    Task { @MainActor in self.receive(data.map(Item.image)) }
                }
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                pending += 1
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    Task { @MainActor in
                        if let url {
                            self.receive(.file(url))
                        } else if hasImage {
                            loadImage()
                        } else {
                            self.receive(nil)
                        }
                    }
                }
            } else if hasImage {
                pending += 1
                loadImage()
            }
        }
        // Nothing usable was dropped: report that at once, so a waiting composer is released.
        if pending == 0 {
            deliver([])
        }
    }

    private func receive(_ item: Item?) {
        if let item {
            items.append(item)
        }
        pending -= 1
        guard pending == 0 else { return }
        Task { await insert() }
    }

    private func insert() async {
        var urls: [URL] = []
        for item in items {
            switch item {
            case let .file(url): urls.append(url)
            case let .image(data):
                if let url = await TerminalImageDropStore.store(data) {
                    urls.append(url)
                }
            }
        }
        deliver(urls)
    }
}

extension View {
    func terminalFileDrop(runtime: WorkspaceSessionRuntime?) -> some View {
        modifier(TerminalFileDropModifier(runtime: runtime))
    }
}
