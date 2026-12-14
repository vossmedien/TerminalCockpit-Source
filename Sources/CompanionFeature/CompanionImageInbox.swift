import CompanionAPI
import Foundation

/// Pictures sent from the iPhone with a chat message, an answer or an instruction, kept as files so
/// the orchestrator or session can open them by path and the user can open them on the Mac.
public struct CompanionImageInbox: Sendable {
    public let directory: URL
    /// nil keeps pictures until their owner removes them (board verdict pictures named in an issue).
    public let keepFor: TimeInterval?

    public init(directory: URL, keepFor: TimeInterval? = CompanionImageInbox.retention) {
        self.directory = directory
        self.keepFor = keepFor
    }

    public static var standard: CompanionImageInbox {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return .init(directory: support.appending(path: "Terminal Cockpit/iPhone-Bilder", directoryHint: .isDirectory))
    }

    /// Claude Code's rule that lets a session read these pictures and nothing else outside its working
    /// directory, also under `dontAsk`. `//` marks an absolute path. User decision 25.10.2026 (review
    /// P2-2): only project leads get it; the coordinator reads the folder through its own read access.
    public var claudeReadRule: String {
        "Read(/\(directory.path)/**)"
    }

    /// How long a picture stays for the orchestrator and its sessions to look at.
    public static let retention: TimeInterval = 7 * 24 * 60 * 60

    /// Writes the JPEG under the command's ID, so a repeated delivery overwrites instead of piling
    /// up, and removes pictures older than `retention`.
    public func store(_ jpeg: Data, commandID: UUID, now: Date = Date()) throws -> URL {
        // Only a JPEG is written; anything else from the phone is refused, not stored as ".jpg".
        guard jpeg.starts(with: [0xFF, 0xD8, 0xFF]) else { throw NotAPicture() }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        removeExpired(now: now)
        let file = directory.appending(path: "\(commandID.uuidString).jpg")
        try jpeg.write(to: file, options: .atomic)
        return file
    }

    /// Removes pictures older than `retention`; also run on its own, so old pictures go even when
    /// no new one arrives.
    public func removeExpired(now: Date = Date()) {
        guard let keepFor else { return }
        let files = FileManager.default
        let old = (try? files.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
        )) ?? []
        for file in old where file.pathExtension == "jpg" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, now.timeIntervalSince(modified) > keepFor {
                try? files.removeItem(at: file)
            }
        }
    }

    public struct NotAPicture: Error {}

    /// The chat text the orchestrator receives: the user's words plus where the picture lies.
    public static func chatText(_ text: String, image: URL) -> String {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = "\(CompanionCommand.imageNotePrefix)\(image.path)]"
        return words.isEmpty ? note : "\(words)\n\n\(note)"
    }

    /// The same on one line, for an answer typed into a terminal dialog where a line break would send.
    public static func inlineText(_ text: String, image: URL) -> String {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = "\(CompanionCommand.imageNotePrefix)\(image.path)]"
        return words.isEmpty ? note : "\(words) \(note)"
    }
}
