import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
public struct ProjectPicker {
    public init() {}

    public func chooseFolder(
        title: String = String(localized: "Projektordner auswählen", bundle: .main),
        initialURL: URL? = nil,
    ) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = String(localized: "Auswählen", bundle: .main)
        panel.directoryURL = initialURL
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        return await selection(from: panel)
    }

    public func chooseApplication(initialURL: URL? = nil) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Bevorzugte IDE auswählen", bundle: .main)
        panel.prompt = String(localized: "Als IDE verwenden", bundle: .main)
        panel.directoryURL = Self.applicationDirectory(for: initialURL)
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        return await selection(from: panel)
    }

    static func applicationDirectory(for initialURL: URL?) -> URL {
        guard let initialURL else {
            return URL(filePath: "/Applications", directoryHint: .isDirectory)
        }
        return initialURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame
            ? initialURL.deletingLastPathComponent()
            : initialURL
    }

    private func selection(from panel: NSOpenPanel) async -> URL? {
        await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }
}
