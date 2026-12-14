import Foundation
import LocalAuthentication
import Security

/// The user's token file, adopted into the data protection keychain (the same path the Jev key takes):
/// the keychain cannot be written from a shell, so the user leaves the token in a private file and the
/// app moves it into its own keychain the first time it finds none. An existing item is replaced only
/// when GitHub rejected it and the file is newer than the item and holds another token (TC#95), so a new
/// token reaches the app once and a rejected file token is never adopted again. The file is checked like
/// the Jev key file (own regular file, no symlink, owner-only, at most 1 KiB).
public extension KeychainBoardTokenSource {
    static let defaultTokenFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/vossmedien/github-board/token")

    /// True when a token is in the keychain afterwards. Never shows a dialog; call it off the main thread.
    @discardableResult
    func adoptTokenFileIfNeeded(at url: URL = Self.defaultTokenFile) -> Bool {
        BoardTokenAdoption.adoptIfMissing(file: url, keychain: self)
    }

    /// After GitHub rejected the stored token: true when a newer token file replaced it. Never shows a
    /// dialog; call it off the main thread.
    @discardableResult
    func replaceRejectedToken(from url: URL = Self.defaultTokenFile) -> Bool {
        BoardTokenAdoption.replaceRejected(file: url, keychain: self)
    }

    /// After GitHub rejected the stored token and no newer file replaced it: true when the token of the
    /// user's `gh` login (`BoardCLIToken`) differs and replaced it. Never shows a dialog; call it off the
    /// main thread.
    @discardableResult
    func replaceRejectedToken(withCLIToken token: String) -> Bool {
        BoardTokenAdoption.replaceRejected(with: token, keychain: self)
    }

    /// The token of an own, owner-only regular file (no symlink, at most 1 KiB, one plausible line).
    static func privateFileToken(at url: URL) -> String? {
        BoardTokenAdoption.privateFile(at: url)?.token
    }
}

/// What the keychain holds under the board item; tests use an in-memory store.
enum BoardStoredToken: Equatable {
    case found(token: String, modified: Date?)
    case missing
    /// Locked, protected or otherwise unreadable: never replaced.
    case unreadable
}

/// The keychain operations the adoption needs.
protocol BoardTokenKeychain {
    func storedToken() -> BoardStoredToken
    func add(_ token: String) -> Bool
    func replace(_ token: String) -> Bool
}

enum BoardTokenAdoption {
    struct PrivateFile: Equatable {
        let token: String
        let modified: Date
    }

    static func adoptIfMissing(file url: URL, keychain: some BoardTokenKeychain) -> Bool {
        switch keychain.storedToken() {
        case .found: return true
        case .unreadable: return false
        case .missing:
            guard let file = privateFile(at: url) else { return false }
            return keychain.add(file.token)
        }
    }

    /// Replaces a rejected item with the file's token only when the file is newer than the item and its
    /// token differs; an item without a modification date is never replaced.
    static func replaceRejected(file url: URL, keychain: some BoardTokenKeychain) -> Bool {
        guard case let .found(stored, modified) = keychain.storedToken(), let modified,
              let file = privateFile(at: url), file.token != stored, file.modified > modified
        else { return false }
        return keychain.replace(file.token)
    }

    /// Replaces a rejected item with another token (the `gh` login's); the same token is never stored
    /// again, so a rejected login cannot loop. An unreadable item is never touched.
    static func replaceRejected(with token: String, keychain: some BoardTokenKeychain) -> Bool {
        switch keychain.storedToken() {
        case let .found(stored, _): token != stored && keychain.replace(token)
        case .missing: keychain.add(token)
        case .unreadable: false
        }
    }

    static func privateFile(at url: URL) -> PrivateFile? {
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
              value.count >= 20, !value.contains(where: \.isWhitespace) else { return nil }
        let modified = Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000,
        )
        return PrivateFile(token: value, modified: modified)
    }
}

extension KeychainBoardTokenSource: BoardTokenKeychain {
    func storedToken() -> BoardStoredToken {
        var query = itemQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return status == errSecItemNotFound ? .missing : .unreadable }
        guard let item = result as? [String: Any], let data = item[kSecValueData as String] as? Data,
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return .unreadable }
        return .found(token: token, modified: item[kSecAttrModificationDate as String] as? Date)
    }

    func add(_ token: String) -> Bool {
        var add = itemQuery()
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(add as CFDictionary, nil)
        return added == errSecSuccess || added == errSecDuplicateItem
    }

    func replace(_ token: String) -> Bool {
        let update = [kSecValueData as String: Data(token.utf8)] as CFDictionary
        return SecItemUpdate(itemQuery() as CFDictionary, update) == errSecSuccess
    }
}
