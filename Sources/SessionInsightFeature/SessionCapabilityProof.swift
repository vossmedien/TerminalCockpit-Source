import CryptoKit
import Foundation

/// The three verdicts for a session capability. `legacy` is deliberately not an error: helpers
/// written before the capability channel keep their narrower, self-declared identity. `forged` is
/// only a token with our key id whose MAC does not belong to any published session.
public enum SessionCapabilityJudgment: Equatable, Sendable {
    case verified(sessionID: String)
    case legacy
    case forged
}

/// Per-tile HMAC capability. The app derives it from a Keychain key and writes it as a 0600 file in
/// the tile's support directory; the MCP helper reads that file and compares its hash with the
/// published snapshot. The key itself never leaves the app and never appears in argv.
public enum SessionCapabilityProof {
    public static let version = "v1"
    public static let fileExtension = "token"

    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Terminal Cockpit/Capabilities", directoryHint: .isDirectory)
    }

    public static func fileURL(forSession sessionID: String, directory: URL = Self.directory) -> URL {
        directory.appending(path: "\(sessionID.lowercased()).\(fileExtension)")
    }

    public static func token(
        forSession sessionID: String, directory: URL = Self.directory,
    ) -> String? {
        guard !sessionID.isEmpty, sessionID.utf8.count <= 128,
              let data = try? Data(contentsOf: fileURL(forSession: sessionID, directory: directory)),
              data.count <= 4096, let token = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Derives `v1.<key id>.<base64url HMAC-SHA256>` for exactly this tile.
    public static func derive(key: Data, keyID: String, sessionID: String) -> String {
        let message = Data("session:\(sessionID.lowercased()):\(keyID)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
        return "\(version).\(keyID).\(base64URL(Data(mac)))"
    }

    public static func keyID(for key: Data) -> String {
        SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Reads the helper's own token file and judges it against the published hashes.
    public static func judge(
        token: String?, snapshot: SessionInsightSnapshot, directory _: URL = Self.directory,
    ) -> SessionCapabilityJudgment {
        guard let token else { return .legacy }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == Substring(version), !parts[1].isEmpty else { return .legacy }
        guard let published = snapshot.capabilityKeyID, parts[1] == Substring(published) else {
            // A token of another (or no longer current) key is not provably ours; it keeps the
            // legacy path instead of breaking installed helpers.
            return .legacy
        }
        let digest = hash(token)
        if let entry = snapshot.sessions.first(where: { $0.capabilityHash == digest }) {
            return .verified(sessionID: entry.id)
        }
        return .forged
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
