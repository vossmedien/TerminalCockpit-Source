import Foundation

public final class LaunchMarkerStore: @unchecked Sendable {
    private let fileURL: URL
    private let fileManager: FileManager
    private let processID: Int32
    private let lock = NSLock()

    public init(
        fileURL: URL,
        fileManager: FileManager = .default,
        processID: Int32 = ProcessInfo.processInfo.processIdentifier,
    ) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        self.processID = processID
    }

    @discardableResult
    public func beginLaunch() throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let previousLaunchDidNotFinish = unfinishedPreviousLaunch()
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try Data("pid=\(processID)\n".utf8).write(to: fileURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        return previousLaunchDidNotFinish
    }

    public func endLaunch() throws {
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        guard belongsToCurrentProcess() else { return }
        try fileManager.removeItem(at: fileURL)
    }

    public var isMarkedActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fileManager.fileExists(atPath: fileURL.path)
    }

    private func unfinishedPreviousLaunch() -> Bool {
        guard fileManager.fileExists(atPath: fileURL.path) else { return false }
        return !belongsToCurrentProcess()
    }

    private func belongsToCurrentProcess() -> Bool {
        guard let data = try? Data(contentsOf: fileURL),
              let value = String(data: data, encoding: .utf8)?
              .trimmingCharacters(in: .whitespacesAndNewlines),
              value == "pid=\(processID)"
        else { return false }
        return true
    }
}
