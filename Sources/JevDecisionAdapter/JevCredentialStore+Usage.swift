import Foundation

extension JevCredentialStore {
    /// Reuses the user's existing credential file without saving a new key or changing ACLs.
    /// The descriptor is checked after NOFOLLOW open so a symlink cannot redirect the read.
    public func usageKey(at url: URL = Self.defaultKeyFile) -> String? {
        if case let .key(key) = usageOutcome(at: url) {
            return key
        }
        return nil
    }

    /// One data query (no separate presence query): not-found is `missing`, any other failure `unavailable`.
    func usageOutcome(at url: URL = Self.defaultKeyFile) -> JevCredentialOutcome {
        // An explicitly changed/removed credential is authoritative. A protected stored item
        // must not silently fall back to another key from the retained legacy file.
        let stored = storedOutcome()
        if hasExplicitCredentialChoice || stored != .missing {
            return stored
        }
        return Self.privateFileKey(at: url).map(JevCredentialOutcome.key) ?? .missing
    }

    static func privateFileKey(at url: URL) -> String? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_size <= 1024 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 1025)
        let count = read(descriptor, &bytes, bytes.count)
        guard count > 0, count <= 1024,
              let value = String(bytes: bytes.prefix(count), encoding: .utf8)?
              .trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isPlausible(value) else { return nil }
        return value
    }
}
