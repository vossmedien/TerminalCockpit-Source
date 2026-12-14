import Foundation

enum TerminalFileDropPayload {
    static func text(for urls: [URL]) -> String? {
        guard !urls.isEmpty, urls.count <= 32 else { return nil }
        let paths = urls.compactMap { url -> String? in
            // Finder may hand over file reference URLs (/.file/id=…); insert the real path.
            let fileURL = (url as NSURL).filePathURL ?? url
            guard fileURL.isFileURL,
                  !fileURL.path.unicodeScalars.contains(where: terminalControlScalars.contains)
            else { return nil }
            return shellEscaped(fileURL.standardizedFileURL.path)
        }
        guard paths.count == urls.count else { return nil }
        let text = paths.joined(separator: " ") + " "
        return text.utf8.count <= 16384 ? text : nil
    }

    /// C0/C1 controls could act as Return or escape sequences in the TUI. Invisible format
    /// characters (such as direction marks in downloaded or screenshot names) are harmless.
    private static let terminalControlScalars: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "\u{00}" ... "\u{1F}")
        set.insert(charactersIn: "\u{7F}" ... "\u{9F}")
        return set
    }()

    private static func shellEscaped(_ path: String) -> String {
        let unquoted = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        if path.unicodeScalars.allSatisfy(unquoted.contains) {
            return path
        }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
