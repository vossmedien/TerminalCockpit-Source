import CompanionAPI
import Foundation
import UIKit

final class CompanionFileLease: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let directory: URL
    let reference: CompanionFileReference
    let validate: @MainActor @Sendable () throws -> Void

    init(
        url: URL, directory: URL, reference: CompanionFileReference,
        validate: @escaping @MainActor @Sendable () throws -> Void,
    ) {
        self.url = url
        self.directory = directory
        self.reference = reference
        self.validate = validate
    }

    deinit {
        let directory = directory
        Task.detached { try? FileManager.default.removeItem(at: directory) }
    }

    func remove() {
        let directory = directory
        Task.detached { try? FileManager.default.removeItem(at: directory) }
    }
}

extension CompanionCommands {
    /// One user tap, one request. The existing foreground refresh receives its bounded reply.
    func openFile(_ reference: CompanionFileReference) async throws -> CompanionFileLease {
        let currentPair = try CompanionSecureEnvironment.notificationRead()
        try currentPair.validate()
        guard await prepareConnectionForSend(), sync.containsFileReference(reference),
              (sync.heartbeat?.accessLevel ?? .off) >= .readOnly else { throw CompanionFileFailure.unavailable }
        try currentPair.validate()
        var command = CompanionCommand(
            action: .readSessionFile, sessionID: reference.source.sessionID, deviceName: UIDevice.current.name,
        )
        command.sourceAccountID = reference.source.accountID
        command.sourceThreadID = reference.source.threadID
        command.fileRequest = reference
        guard await send(command) != nil else { throw CompanionFileFailure.offline }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            try Task.checkCancellation()
            try currentPair.validate()
            guard sync.containsFileReference(reference) else { throw CompanionFileFailure.changed }
            if let reply = try sync.takeFileReply(for: command) {
                let temporary = try await Task.detached {
                    try currentPair.withCurrent { try Self.writeTemporaryFile(reply) }
                }.value
                let lease = CompanionFileLease(
                    url: temporary.url,
                    directory: temporary.directory,
                    reference: reference,
                ) {
                    try currentPair.validate()
                    guard self.sync.containsFileReference(reference) else { throw CompanionFileFailure.changed }
                }
                do { try Task.checkCancellation(); try lease.validate(); return lease }
                catch { lease.remove(); throw error }
            }
            if let result = sync.results[command.commandID] {
                throw FileOpenRejection(detail: result.detail ?? CompanionFileFailure.unavailable.localizedDescription)
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw CompanionFileFailure.offline
    }

    private nonisolated static func writeTemporaryFile(_ reply: CompanionFileReply) throws
        -> (url: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("companion-file-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: reply.name).pathExtension.lowercased()
        // Quick Look reads source/Markdown as plain text; bytes remain exactly the Mac's file.
        var name = reply.name
        if CompanionFileLink.textExtensions.contains(ext) {
            while name.utf8.count > 240 {
                name.removeLast()
            }
            name += ".txt"
        }
        let url = directory.appendingPathComponent(name)
        do { try reply.data.write(to: url, options: [.atomic, .completeFileProtection]); return (url, directory) }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
}

private struct FileOpenRejection: LocalizedError {
    let detail: String
    var errorDescription: String? {
        detail
    }
}
