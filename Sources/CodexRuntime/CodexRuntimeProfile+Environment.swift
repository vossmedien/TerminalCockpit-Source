import Foundation

extension CodexRuntimeProfile {
    static let trustedExecutablePath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// Appends a private CLI alias directory after the system directories so it cannot shadow them.
    static func trustedExecutablePath(appending directory: URL?) -> String {
        guard let path = directory?.path, path.hasPrefix("/"), !path.contains(":"),
              path.rangeOfCharacter(from: .controlCharacters) == nil
        else { return trustedExecutablePath }
        return "\(trustedExecutablePath):\(path)"
    }

    static let allowedHostEnvironmentKeys: Set<String> = [
        "ALL_PROXY", "COLORTERM", "HTTP_PROXY", "HTTPS_PROXY", "LANG", "LC_ALL", "LC_CTYPE",
        "NO_PROXY", "SYSTEM_VERSION_COMPAT", "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION",
        "all_proxy", "http_proxy", "https_proxy", "no_proxy",
    ]

    static let credentialBearingProxyKeys: Set<String> = [
        "ALL_PROXY", "HTTP_PROXY", "HTTPS_PROXY", "all_proxy", "http_proxy", "https_proxy",
    ]

    static let noProxyKeys: Set<String> = ["NO_PROXY", "no_proxy"]

    static let allowedProxySchemes: Set<String> = ["http", "https", "socks", "socks5", "socks5h"]

    static func isSafeHostEnvironmentValue(_ value: String, for key: String) -> Bool {
        guard !value.isEmpty,
              value.count <= 4096,
              value.rangeOfCharacter(from: .controlCharacters) == nil
        else {
            return false
        }
        if credentialBearingProxyKeys.contains(key) {
            return isSafeProxyURL(value)
        }
        if noProxyKeys.contains(key) {
            return isSafeNoProxyList(value)
        }
        return value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    static func isSafeProxyURL(_ value: String) -> Bool {
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !value.contains("@"),
              let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              allowedProxySchemes.contains(scheme),
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/"
        else {
            return false
        }
        return true
    }

    static func isSafeNoProxyList(_ value: String) -> Bool {
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._:*[],/%",
        )
        let entries = value.split(separator: ",", omittingEmptySubsequences: false)
        return !entries.isEmpty && entries.allSatisfy { entry in
            let candidate = entry.trimmingCharacters(in: .whitespaces)
            return !candidate.isEmpty
                && candidate.count <= 255
                && candidate.unicodeScalars.allSatisfy(allowed.contains)
                && !candidate.contains("@")
                && !candidate.contains("?")
                && !candidate.contains("#")
        }
    }

    static func configString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }
}
