import CodexRuntime
import Darwin
import Foundation

struct DoctorTemporaryWorkspace: Sendable {
    private static let directoryPrefix = "terminal-cockpit-doctor-"

    let root: URL
    let workingDirectory: URL
    let logDirectory: URL

    static func create(fileManager: FileManager = .default) throws -> Self {
        let base = CodexRuntimePaths.canonicalTemporaryDirectory(fileManager: fileManager)
        let root = base.appending(
            path: "\(directoryPrefix)\(UUID().uuidString)",
            directoryHint: .isDirectory,
        )
        do {
            try createPrivateDirectory(root, fileManager: fileManager)
            let workingDirectory = root.appending(path: "WorkingDirectory", directoryHint: .isDirectory)
            let logDirectory = root.appending(path: "Logs", directoryHint: .isDirectory)
            try createPrivateDirectory(workingDirectory, fileManager: fileManager)
            try createPrivateDirectory(logDirectory, fileManager: fileManager)
            return Self(root: root, workingDirectory: workingDirectory, logDirectory: logDirectory)
        } catch {
            try? fileManager.removeItem(at: root)
            throw error
        }
    }

    func remove(fileManager: FileManager = .default) {
        let base = CodexRuntimePaths.canonicalTemporaryDirectory(fileManager: fileManager)
        let suffix = String(root.lastPathComponent.dropFirst(Self.directoryPrefix.count))
        guard root.deletingLastPathComponent().path == base.path,
              root.lastPathComponent.hasPrefix(Self.directoryPrefix),
              UUID(uuidString: suffix) != nil,
              CodexRuntimePaths.canonicalExistingURL(root)?.path == root.path
        else {
            return
        }
        try? fileManager.removeItem(at: root)
    }
}

private extension DoctorTemporaryWorkspace {
    static func createPrivateDirectory(_ url: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700],
        )
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard CodexRuntimePaths.canonicalExistingURL(url)?.path == url.path,
              attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700
        else {
            throw DoctorTemporaryWorkspaceError.unsafeDirectory
        }
    }
}

private enum DoctorTemporaryWorkspaceError: Error {
    case unsafeDirectory
}
