import CryptoKit
import Darwin
import Foundation
import os

/// The installation-local HMAC key of fence IDs: a file in the app's support folder (no keychain,
/// which may block), created once with owner-only access. When it cannot be read or written, or
/// without a file (test runners), the key lives only in this process; IDs then change on the next launch.
final class CockpitRelayFenceKey: @unchecked Sendable {
    static let fileVariable = "TERMINAL_COCKPIT_RELAY_FENCE_KEY_FILE"
    static let shared = CockpitRelayFenceKey(
        file: defaultFile(ProcessInfo.processInfo.environment, processName: ProcessInfo.processInfo.processName),
    )

    let file: URL?

    /// `TERMINAL_COCKPIT_RELAY_FENCE_KEY_FILE` names another file; a test runner never touches the
    /// app's support folder and keeps its key in memory.
    static func defaultFile(_ environment: [String: String], processName: String) -> URL? {
        if let path = environment[fileVariable], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let testRunner = ["xctest", "swiftpm-testing-helper"].contains(processName)
            || environment["XCTestConfigurationFilePath"] != nil || environment["XCTestSessionIdentifier"] != nil
        guard !testRunner else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Terminal Cockpit/relay-fence.key")
    }

    private let lock = NSLock()
    private var cached: SymmetricKey?

    init(file: URL?) {
        self.file = file
    }

    var key: SymmetricKey {
        lock.withLock {
            if let cached {
                return cached
            }
            let loaded = file.flatMap(Self.load)
            if file != nil, loaded == nil {
                // Comparisons rebuild stored texts with their recorded ID, so a process-only key
                // changes new IDs but never unbinds a waiting intent.
                Self.logger.error("relay fence key unavailable; this process uses a key of its own")
            }
            let key = loaded ?? SymmetricKey(size: .bits256)
            cached = key
            return key
        }
    }

    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "relay-fence")

    /// Reads the file, or creates it exclusively with owner-only access; a concurrent creator wins
    /// and its 32 bytes are read after a short wait. A file that stays short or is readable by
    /// others is replaced, so a broken file never becomes a lasting state.
    static func load(_ file: URL) -> SymmetricKey? {
        if FileManager.default.fileExists(atPath: file.path) {
            return readWritten(file) ?? replace(file)
        }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
        )
        guard let fresh = writeExclusively(file) else {
            return errno == EEXIST ? readWritten(file) ?? replace(file) : nil
        }
        return fresh
    }

    /// A new key in a fresh file (`O_EXCL`, 0600); a failed or short write removes the file again.
    private static func writeExclusively(_ file: URL) -> SymmetricKey? {
        let descriptor = Darwin.open(file.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { return nil }
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let written = fresh.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        Darwin.close(descriptor)
        guard written == fresh.count else {
            unlink(file.path)
            return nil
        }
        return SymmetricKey(data: fresh)
    }

    /// Writes a new key next to the broken file and renames it over; the key read back wins.
    private static func replace(_ file: URL) -> SymmetricKey? {
        let temporary = file.deletingLastPathComponent().appending(path: ".relay-fence-\(UUID().uuidString).key")
        guard writeExclusively(temporary) != nil else { return nil }
        guard rename(temporary.path, file.path) == 0 else {
            unlink(temporary.path)
            return nil
        }
        return readWritten(file)
    }

    /// Another process may still be writing: retry briefly until all 32 bytes are there.
    private static func readWritten(_ file: URL) -> SymmetricKey? {
        for attempt in 0 ..< 5 {
            if let key = read(file) {
                return key
            }
            if attempt < 4 {
                usleep(20000)
            }
        }
        return nil
    }

    /// Only an owner-only file of this user is trusted.
    private static func read(_ file: URL) -> SymmetricKey? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              (attributes[.posixPermissions] as? Int).map({ $0 & 0o077 == 0 }) == true,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let data = try? Data(contentsOf: file), data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }
}
