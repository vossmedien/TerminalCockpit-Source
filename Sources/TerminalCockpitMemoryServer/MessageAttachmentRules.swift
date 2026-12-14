import Darwin
import Foundation

/// The fixed rules behind `MessageAttachments` (#26): secret deny list, names, head bytes, retention.
extension MessageAttachments {
    /// Secrets never leave their folder, however they are named in the message.
    static func refuseSecret(_ resolved: String, root: String) throws {
        let components = String(resolved.dropFirst(root.count)).split(separator: "/").map { $0.lowercased() }
        let base = components.last ?? ""
        let refusedFolders: Set = [".ssh", ".gnupg", ".git", ".aws", "keychains"]
        let refused = components.contains(where: refusedFolders.contains)
            || base.hasPrefix(".env") || base.hasPrefix("auth") || base.hasPrefix("id_rsa")
            || base.hasPrefix("id_ed25519") || base.contains("secret") || base.contains("credential")
            || [".key", ".pem", ".p12", ".pfx", ".keychain", ".keychain-db"].contains(where: base.hasSuffix)
        if refused {
            throw Failure.secret((resolved as NSString).lastPathComponent)
        }
    }

    static func sanitized(_ name: String) -> String {
        let base = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let cleaned = String(String.UnicodeScalarView(base.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        })).trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        let fallback = cleaned.isEmpty ? "anhang" : cleaned
        guard fallback.count > maximumNameLength else { return fallback }
        let ext = (fallback as NSString).pathExtension
        return String(fallback.prefix(maximumNameLength - ext.count - 1)) + "." + ext
    }

    /// A light content check so a renamed binary cannot pass as a PDF or image.
    static func matchesType(_ data: Data, extension fileExtension: String) -> Bool {
        let head = [UInt8](data.prefix(12))
        switch fileExtension {
        case "pdf": return head.starts(with: Array("%PDF-".utf8))
        case "png": return head.starts(with: [0x89, 0x50, 0x4E, 0x47])
        case "jpg", "jpeg": return head.starts(with: [0xFF, 0xD8, 0xFF])
        case "heic": return head.count >= 12 && Array(head[4 ..< 8]) == Array("ftyp".utf8)
        default: return !data.prefix(8192).contains(0) // XML, CSV, TXT: text, no NUL bytes
        }
    }

    /// Removes stored copies after the retention period; only this store is touched.
    static func prune(_ store: URL, now: Date) {
        let manager = FileManager.default
        guard let folders = try? manager.contentsOfDirectory(
            at: store, includingPropertiesForKeys: [.contentModificationDateKey],
        ) else { return }
        for folder in folders {
            // A reused copy is touched on every send, so its retention starts again.
            guard let used = try? folder.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate, now.timeIntervalSince(used) > retention else { continue }
            if let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                for file in files {
                    try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
            }
            try? manager.removeItem(at: folder)
        }
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
