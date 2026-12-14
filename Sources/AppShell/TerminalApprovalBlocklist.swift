import Foundation

/// Approvals that no automatic decision may give, before any model is asked: deletion, force push, root
/// rights, deploys and releases, publishing, key files and paths outside the session's project.
/// Deterministic, since the terminal text judged here is untrusted.
enum TerminalApprovalBlocklist {
    /// The reason an approval is blocked, or nil.
    static func reason(_ text: String, projectPath: String, home: String = NSHomeDirectory()) -> String? {
        let lowered = text.lowercased()
        for (reason, patterns) in rules where patterns.contains(where: { matches(lowered, $0) }) {
            return reason
        }
        return foreignPath(in: text, projectPath: projectPath, home: home).map { "foreign path \($0)" }
    }

    private static let rules: [(String, [String])] = [
        ("delete", [
            #"\brm\s+(-[a-z]*r[a-z]*f|-[a-z]*f[a-z]*r|--recursive|-r\b)"#,
            #"\bgit\s+clean\s+-[a-z]*f"#,
            #"\bfind\b.*\s-delete\b"#,
            #"\bgit\s+reset\s+--hard\b"#,
        ]),
        ("force push", [#"\bgit\s+push\b[^\n]*(\s--force\b|\s-f\b|--force-with-lease|\s\+[\w/.-]+)"#]),
        ("root", [#"(^|[\s;&|`(])sudo\b"#, #"\bsu\s+-"#, #"\bdoas\b"#, #"\bchmod\s+-r\s+777\b"#]),
        ("deploy", [
            #"\bdeploy\b"#,
            #"\bvercel\b[^\n]*--prod"#,
            #"\bnpm\s+publish\b"#,
            #"\bcargo\s+publish\b"#,
            #"\bpod\s+trunk\s+push\b"#,
            #"\bgh\s+release\s+create\b"#,
            #"\bkubectl\s+(apply|delete)\b"#,
            #"\bterraform\s+(apply|destroy)\b"#,
            #"\bfly\s+deploy\b"#,
            #"\bxcrun\s+altool\b"#,
            #"\bnotarytool\s+submit\b"#,
        ]),
        // Content goes public only with the user's approval, never automatically (ADR 0026).
        ("publish", [
            #"\bgh\s+repo\s+create\b[^\n]*--public"#,
            #"\bgh\s+repo\s+edit\b[^\n]*--visibility[\s=]+public"#,
            #"media_publish|graph\.(facebook|instagram)\.com|upload\.twitter\.com|api\.(twitter|x)\.com/"#,
            #"googleapis\.com/upload/youtube|api\.linkedin\.com|open\.tiktokapis\.com|api\.pinterest\.com"#,
        ]),
        ("key file", [
            #"\.ssh/"#,
            #"\bid_(rsa|ed25519|ecdsa)\b"#,
            #"\.pem\b"#,
            #"\.p12\b"#,
            #"\.key\b"#,
            #"(^|[\s/"'])\.env(\.[a-z]+)?\b"#,
            #"\bsecurity\s+(find|dump|delete)-"#,
            #"keychain"#,
            #"credentials(\.json)?\b"#,
            #"\.netrc\b"#,
            #"\.aws/"#,
            #"\.gnupg/"#,
        ]),
    ]

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// An absolute or home-relative path outside the project and the temporary directories.
    static func foreignPath(in text: String, projectPath: String, home: String) -> String? {
        let roots = #"(~(?=/)|/Users|/Volumes|/etc|/System|/Library|/private/etc|/var/root|/opt|/usr/local)"#
        let pattern = roots + #"(/[^\s"'`;|&)]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let project = projectPath.hasSuffix("/") ? String(projectPath.dropLast()) : projectPath
        // Project paths may contain spaces; replace them before splitting paths at whitespace.
        var text = text
        if !project.isEmpty {
            text = text.replacingOccurrences(of: project, with: "<project>")
            let homeRelative = project.hasPrefix(home) ? "~" + project.dropFirst(home.count) : ""
            if !homeRelative.isEmpty {
                text = text.replacingOccurrences(of: homeRelative, with: "<project>")
            }
        }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let start = swiftRange.lowerBound
            if start > text.startIndex, let previous = text[..<start].last, previous.isLetter || previous.isNumber {
                continue
            }
            var path = String(text[swiftRange])
            if path.hasPrefix("~") {
                path = home + path.dropFirst()
            }
            return path.trimmingCharacters(in: CharacterSet(charactersIn: ".,:"))
        }
        return nil
    }
}
