import AppKit
import CoreDomain
import Foundation
import OSLog
import UniformTypeIdentifiers

/// Writes dropped image data (browser images, screenshot thumbnails) to a private cache file so the
/// CLI can reference it by path like any other dropped file.
enum TerminalImageDropStore {
    static let maximumBytes = 25 * 1024 * 1024

    static func store(_ raw: Data) async -> URL? {
        guard raw.count <= maximumBytes, let data = NSBitmapImageRep(data: raw)?.representation(
            using: .png,
            properties: [:],
        )
        else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appending(path: "Terminal Cockpit/Dropped Images", directoryHint: .isDirectory)
            let file = directory.appending(path: "bild-\(UUID().uuidString.prefix(8)).png")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                return file
            } catch {
                return nil
            }
        }.value
    }
}

extension WorkspaceSessionRuntime {
    /// Handles drops that reach the terminal view itself: file paths are inserted directly,
    /// image data is cached as PNG first. Nothing is submitted.
    func acceptTerminalDrop(urls: [URL], images: [Data]) -> Bool {
        let state = String(describing: lifecycle.state)
        let running = lifecycle.isRunning
        terminalDropLogger.notice("drop runtime running=\(running, privacy: .public) state=\(state, privacy: .public)")
        guard lifecycle.isRunning, !urls.isEmpty || !images.isEmpty else { return false }
        guard !images.isEmpty else { return insertDroppedFilePaths(urls) }
        let originalAccount = accountID
        let originalPID = lifecycle.processIdentifier
        CockpitAccountWorkReserve.shared.inputFeedback[sessionID] = String(
            localized: "Bilder werden für den Entwurf vorbereitet.", bundle: .main,
        )
        Task { @MainActor in
            await insertDroppedImages(urls: urls, images: images, account: originalAccount, process: originalPID)
        }
        // The gesture is queued; the visible feedback reports preparation, not delivery.
        return true
    }

    private func insertDroppedImages(urls: [URL], images: [Data], account: AccountID, process: Int32?) async {
        var stored: [URL] = []
        for image in images {
            guard lifecycle.isRunning, accountID == account, lifecycle.processIdentifier == process else { break }
            if let path = await TerminalImageDropStore.store(image) {
                stored.append(path)
            }
        }
        guard stored.count == images.count, lifecycle.isRunning,
              accountID == account, lifecycle.processIdentifier == process else {
            stored.forEach { try? FileManager.default.removeItem(at: $0) }
            CockpitAccountWorkReserve.shared.inputFeedback[sessionID] = String(
                localized: "Bilder nicht eingefügt: Session oder Bildvorbereitung nicht verfügbar.", bundle: .main,
            )
            return
        }
        if !insertDroppedFilePaths(urls + stored) {
            stored.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }
}

let terminalDropLogger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "TerminalDrop")
