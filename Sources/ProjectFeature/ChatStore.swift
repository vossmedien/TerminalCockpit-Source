import Foundation

/// The folders of chats that belong to no project (ADR 0026): one root in the app's own data,
/// beside the delegation inbox, and a folder per chat named by its local day, title and short ID.
/// Nothing here touches the user's projects; the app calls it off the main actor.
public struct ChatStore: Sendable {
    public let root: URL

    public init(root: URL = ChatStore.standardRoot) {
        self.root = root
    }

    /// `~/Library/Application Support/Terminal Cockpit/Chats`.
    public static var standardRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appending(path: "Terminal Cockpit/Chats", directoryHint: .isDirectory)
    }

    /// Creates the root with the rules at its top and returns it as a project path.
    public func prepareRoot(rules: String, files: [String]) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for file in Set(files) {
            let target = root.appending(path: file)
            if !FileManager.default.fileExists(atPath: target.path) {
                try Data(rules.utf8).write(to: target, options: .atomic)
            }
        }
        return root.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// A new folder such as `2026-09-29-instagram-seiten-a1b2c3`, numbered when that name is taken,
    /// with the rules under each instruction file name the CLIs read in their working folder.
    /// Claiming the folder by creating it keeps chats of the same name that start together apart.
    public func makeChatFolder(
        title: String, shortID: String, rules: String, files: [String], now: Date = Date(),
        timeZone: TimeZone = .current, authorize: (@Sendable () throws -> Void)? = nil,
    ) throws -> URL {
        let manager = FileManager.default
        try authorize?()
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let base = Self.folderName(title: title, shortID: shortID, now: now, timeZone: timeZone)
        for number in 1 ... 999 {
            let folder = root.appending(path: number == 1 ? base : "\(base)-\(number)", directoryHint: .isDirectory)
            try authorize?()
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                // Another chat of the same name claimed it first.
                if manager.fileExists(atPath: folder.path) {
                    continue
                }
                throw error
            }
            try write(rules, files: files, in: folder, authorize: authorize)
            return folder.standardizedFileURL.resolvingSymlinksInPath()
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// One schedule/action identity has one folder across retries, even before journal claim.
    /// A conflicting folder or instruction file is rejected rather than numbered or overwritten.
    public func makeBoundChatFolder(
        identity: String, rules: String, files: [String],
        authorize: @escaping @Sendable () throws -> Void,
        authorizeAsync: @escaping @Sendable () async throws -> Void,
    ) async throws -> URL {
        guard identity.count == 64, identity.utf8.allSatisfy({
            (48 ... 57).contains($0) || (97 ... 102).contains($0)
        }) else { throw CocoaError(.fileWriteInvalidFileName) }
        let folder = root.appending(path: "scheduled-chat-" + identity, directoryHint: .isDirectory)
        try await authorizeAsync()
        try Task.checkCancellation()
        try authorize()
        try requireBoundDirectory(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await authorizeAsync()
        try Task.checkCancellation()
        try authorize()
        try requireBoundDirectory(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in Set(files) {
            try await authorizeAsync()
            try Task.checkCancellation()
            try authorize()
            try requireBoundDirectory(folder)
            try writeBoundRules(rules, file: file, in: folder)
        }
        return folder.standardizedFileURL
    }

    private func requireBoundDirectory(_ directory: URL) throws {
        guard directory.standardizedFileURL == directory.standardizedFileURL.resolvingSymlinksInPath() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            throw CocoaError(.fileWriteFileExists)
        }
    }

    private func writeBoundRules(_ rules: String, file: String, in folder: URL) throws {
        guard !file.isEmpty, file != ".", file != "..", !file.contains("/"), !file.contains("\\") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let destination = folder.appending(path: file)
        guard destination.standardizedFileURL == destination.resolvingSymlinksInPath() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let data = Data(rules.utf8)
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try Data(contentsOf: destination) == data else { throw CocoaError(.fileWriteFileExists) }
        } else {
            try data.write(to: destination, options: .withoutOverwriting)
        }
    }

    /// Moves one chat's folder to the Trash, never the root or anything outside it. Only the
    /// user's confirmed "delete with folder" calls this; deleting a chat otherwise keeps its files.
    public func trash(_ folder: URL) throws {
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        let target = folder.standardizedFileURL.resolvingSymlinksInPath().path
        guard target.hasPrefix(base + "/") else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.trashItem(at: URL(fileURLWithPath: target, isDirectory: true), resultingItemURL: nil)
    }

    /// The local day, the first words of the title and the short ID: `2026-09-30-video-a1b2c3`.
    public static func folderName(title: String, shortID: String, now: Date, timeZone: TimeZone = .current) -> String {
        let day = now.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day())
        let words = title.lowercased().folding(options: .diacriticInsensitive, locale: Locale(identifier: "de"))
            .split { !$0.isLetter && !$0.isNumber }.prefix(4).joined(separator: "-").prefix(60)
        return "\(day)-\(words.isEmpty ? "chat" : String(words))-\(shortID)"
    }

    /// Six hex digits that name a chat in its folder and its report ID.
    public static func shortID(_ uuid: UUID = UUID()) -> String {
        String(uuid.uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
    }

    private func write(
        _ rules: String, files: [String], in folder: URL, authorize: (@Sendable () throws -> Void)? = nil,
    ) throws {
        for file in Set(files) {
            try authorize?()
            try Data(rules.utf8).write(to: folder.appending(path: file), options: .atomic)
        }
    }
}
