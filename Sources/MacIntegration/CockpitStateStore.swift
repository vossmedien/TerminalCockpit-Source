import Darwin
import Foundation

/// One JSON document per key in the app's own support folder, for cockpit collections that outgrow
/// the user defaults. macOS refuses a defaults write of 4 MB or more and the state is then lost; a
/// file has no such limit.
///
/// A read never guesses: a missing file and an unreadable one are different answers, because only a
/// missing file may be replaced. Overwriting after `EACCES`/`EIO` would turn a temporary fault into
/// permanent data loss.
public struct CockpitStateStore: Sendable {
    /// Names another folder instead of the app's own; the test runner never touches it.
    public static let directoryVariable = "TERMINAL_COCKPIT_STATE_DIRECTORY"

    public enum ReadResult: Equatable {
        case missing
        case data(Data)
        /// The file exists but could not be read; its bytes are unknown and must not be replaced.
        case unreadable(Int32)
    }

    public let directory: URL
    /// The file extension of every document; the business defaults keep binary property lists.
    public let pathExtension: String
    /// How an unreadable document is moved aside. Tests inject a failure here so that only the
    /// quarantine fails while ordinary writes still work.
    private let moveAside: @Sendable (URL, URL) throws -> Void

    public init(directory: URL, pathExtension: String = "json") {
        self.init(directory: directory, pathExtension: pathExtension) {
            try FileManager.default.moveItem(at: $0, to: $1)
        }
    }

    init(
        directory: URL, pathExtension: String = "json", moveAside: @escaping @Sendable (URL, URL) throws -> Void,
    ) {
        self.directory = directory
        self.pathExtension = pathExtension
        self.moveAside = moveAside
    }

    /// `~/Library/Application Support/Terminal Cockpit/State`; a test runner gets its own folder.
    public static var standard: CockpitStateStore {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment[directoryVariable], !path.isEmpty {
            return CockpitStateStore(directory: URL(fileURLWithPath: path, isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Terminal Cockpit/State", directoryHint: .isDirectory)
        let testRunner = ["xctest", "swiftpm-testing-helper"]
            .contains(ProcessInfo.processInfo.processName)
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
        guard testRunner else { return CockpitStateStore(directory: support) }
        return CockpitStateStore(
            directory: FileManager.default.temporaryDirectory
                .appending(path: "TerminalCockpitState-\(getpid())", directoryHint: .isDirectory),
        )
    }

    public func url(for key: String) -> URL {
        directory.appending(path: key, directoryHint: .notDirectory).appendingPathExtension(pathExtension)
    }

    /// `ENOENT` means "no document yet"; every other failure leaves the document unknown.
    public func read(_ key: String) -> ReadResult {
        let path = url(for: key).path
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            return errno == ENOENT ? .missing : .unreadable(errno)
        }
        defer { Darwin.close(descriptor) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 {
                return .data(data)
            }
            guard count > 0 else {
                return .unreadable(errno)
            }
            data.append(buffer, count: count)
        }
    }

    /// Replaces the document atomically and owner-only. The permissions are set on the temporary file
    /// before it is moved into place, so a replaced document is never reported as a failed write.
    @discardableResult
    public func write(_ data: Data, for key: String) -> Bool {
        let file = url(for: key)
        let temporary = directory.appending(path: ".\(key).\(UUID().uuidString).tmp")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
            )
            try data.write(to: temporary, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            if FileManager.default.fileExists(atPath: file.path) {
                _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: file)
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
    }

    /// Moves an unreadable document aside instead of deleting it, so a corrupt or truncated file can
    /// still be inspected and is never silently replaced by an empty one. The name carries
    /// milliseconds and a short identity, so two attempts in the same second cannot collide.
    @discardableResult
    public func quarantine(_ key: String, now: Date = Date()) -> URL? {
        let millis = Int((now.timeIntervalSince1970 * 1000).rounded())
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let target = directory.appending(
            path: "\(key).corrupt-\(millis)-\(suffix).\(pathExtension)", directoryHint: .notDirectory,
        )
        do {
            try moveAside(url(for: key), target)
            return target
        } catch {
            return nil
        }
    }

    public func remove(_ key: String) {
        try? FileManager.default.removeItem(at: url(for: key))
    }
}
