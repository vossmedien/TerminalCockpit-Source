import Foundation

/// A message in Claude Code's cross-session format (observed in 2.1.285, ADR 0027). The receiving
/// session shows it apart from its input line as "Message from @<name>" and tells the model it was
/// not typed by the user. It rebuilds the envelope from what it parsed and trusts `from-name` and
/// `from-mode` only when that rebuild matches byte for byte, so the attributes keep their fixed
/// order and the body is escaped at least wherever the receiver would escape it.
public struct ClaudePeerEnvelope: Equatable, Sendable {
    /// The receiver delivers at once only a sender of its own class and holds any other message
    /// for its user's approval: `bypass` for a session that runs tools without asking.
    public enum ModeClass: String, Sendable {
        case bypass
        case prompting

        /// The class of a tile from its current permission mode (the transcript's last
        /// `permission-mode` record): plan mode counts as bypass where bypass is available.
        public static func of(permissionMode: String?, launchedBypass: Bool) -> Self {
            switch permissionMode ?? (launchedBypass ? "bypassPermissions" : "default") {
            case "bypassPermissions": .bypass
            case "plan": launchedBypass ? .bypass : .prompting
            default: .prompting
            }
        }
    }

    public static let tag = "cross-session-message"
    /// The receiver drops a line over 1 MiB; a longer body goes as a file (`oversized`).
    public static let maximumBodyBytes = 200_000

    public let messageID: String
    /// The name the receiver shows and quotes in its notices.
    public let senderName: String
    /// The envelope as the receiver's model sees it.
    public let content: String

    public init(body: String, senderName: String, mode: ModeClass, messageID: String = UUID().uuidString.lowercased()) {
        self.messageID = messageID
        let name = Self.sanitizedName(senderName)
        self.senderName = name
        let normalized = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        content = "<\(Self.tag) from-name=\"\(name)\" from-mode=\"\(mode.rawValue)\">\n"
            + Self.escaped(normalized) + "\n</\(Self.tag)>"
    }

    /// The bytes for the socket: the auth line when a token is given (only Windows requires one),
    /// then the message, each one JSON object on its own line. `priority: next` hands it over after
    /// the current tool result.
    public func lines(token: String?) throws -> Data {
        var data = Data()
        if let token {
            data += try JSONSerialization.data(withJSONObject: ["type": "auth", "token": token])
            data.append(0x0A)
        }
        let message: [String: Any] = [
            "msgV": 1, "msg_id": messageID, "type": "user", "priority": "next",
            "message": ["role": "user", "content": content],
        ]
        data += try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        return data
    }

    /// Characters the receiver reads as `<`; it escapes any of them that could open a closing tag.
    static let openCharacters: Set<Unicode.Scalar> = [
        "<", "\u{FF1C}", "\u{FE64}", "\u{2329}", "\u{27E8}", "\u{3008}", "\u{2039}", "\u{02C2}", "\u{1438}",
        "\u{276C}", "\u{276E}", "\u{2770}", "\u{29FC}", "\u{226E}", "\u{227A}", "\u{22D6}",
    ]
    static let slashCharacters: Set<Unicode.Scalar> = ["/", "\u{FF0F}", "\u{2215}", "\u{2044}"]

    /// The body as it is unless it names the closing tag in some spelling; then every `<`-like
    /// character that some slash follows becomes `<\` unless it already is. That is a superset of the
    /// receiver's own escaping (`<`, fillers, a slash, fillers, then the tag), so its rebuild changes
    /// nothing, while ordinary text such as `Array<String>` or `<5 s` beside a path stays unchanged.
    static func escaped(_ body: String) -> String {
        guard namesTag(body) else { return body }
        let scalars = Array(body.unicodeScalars)
        var slashLater = [Bool](repeating: false, count: scalars.count + 1)
        for index in scalars.indices.reversed() {
            slashLater[index] = slashLater[index + 1] || slashCharacters.contains(scalars[index])
        }
        var result = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            let escapedAlready = index + 1 < scalars.count && scalars[index + 1] == "\\"
            if openCharacters.contains(scalar), !escapedAlready, slashLater[index + 1] {
                result.append(contentsOf: "<\\".unicodeScalars)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// Whether the letters of `text`, folded for case, width and accents and without anything else
    /// (dashes, invisible and combining characters, Hangul fillers), contain the tag's letters. The
    /// receiver allows only such characters between the letters of the tag it escapes.
    static func namesTag(_ text: String) -> Bool {
        let folded = text.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
        let fillers: Set<Unicode.Scalar> = ["\u{115F}", "\u{1160}", "\u{3164}", "\u{FFA0}"]
        let letters = folded.unicodeScalars.filter { scalar in
            (scalar.properties.isAlphabetic || scalar.properties.numericType != nil) && !fillers.contains(scalar)
                && ![.nonspacingMark, .spacingMark, .enclosingMark].contains(scalar.properties.generalCategory)
        }
        let word = String(String.UnicodeScalarView(letters)).lowercased()
        return word.replacingOccurrences(of: "\u{017F}", with: "s").contains(tag.filter(\.isLetter))
    }

    /// What the receiver keeps of a name: no quotes or angle brackets, no control or format
    /// characters, at most 64 characters (it would cut a longer one and the rebuild would differ).
    static func sanitizedName(_ name: String) -> String {
        let removed = CharacterSet(charactersIn: "\"<>").union(.controlCharacters).union(.illegalCharacters)
        let kept = String(String.UnicodeScalarView(name.unicodeScalars.filter { scalar in
            !removed.contains(scalar) && ![.format, .lineSeparator, .paragraphSeparator, .surrogate]
                .contains(scalar.properties.generalCategory)
        })).trimmingCharacters(in: .whitespaces)
        return String(kept.prefix(64)).trimmingCharacters(in: .whitespaces)
    }
}

/// TC#268 P5: a body over the channel's limit was typed into the tile. It goes as a file readable only by
/// this user, and a short message names its path (measured on Claude Code 2.1.337, TC#272: 205,710 bytes;
/// Claude read the file and answered the marker at its end, the composer stayed empty). Like an image's
/// path (ADR 0027 „Bilder und Pfade“), a tile without read access asks its usual permission question.
extension ClaudePeerEnvelope {
    public static var oversizeDirectory: URL {
        ClaudeUsageBridge.directory.appending(path: "peer-messages", directoryHint: .isDirectory)
    }

    /// Files older than this are removed before the next one is written; a tile reads its file at once.
    static let oversizeRetention: TimeInterval = 7 * 24 * 3600

    /// The most a body may carry inline under `senderName`: the user channel's record holds a text twice.
    static func inlineLimit(senderName: String) -> Int {
        ClaudeUserChannel.isUserName(senderName) ? ClaudeUserChannel.maximumBytes : maximumBodyBytes
    }

    /// `body` as it is when it fits, else the message naming the file that now holds it (0600 before its
    /// first byte). nil file: nothing was written. Throws `tooLong` when the file cannot be written.
    static func oversized(
        _ body: String, senderName: String, messageID: String, directory: URL = oversizeDirectory, now: Date = Date(),
    ) throws -> (body: String, file: URL?) {
        guard body.utf8.count > inlineLimit(senderName: senderName) else { return (body, nil) }
        do {
            let file = try writeOversizeFile(body, messageID: messageID, in: directory, now: now)
            return (oversizeReference(to: file, of: body), file)
        } catch {
            throw ClaudePeerUnavailable.tooLong
        }
    }

    /// The first line comes first and unchanged: `ClaudePeerTranscript.receivedPeerMessage` finds a
    /// message by it, so a first message that went as a file is not sent again after a restart.
    static func oversizeReference(to file: URL, of body: String) -> String {
        let first = body.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) }
        let lead = first.map { String($0.prefix(200)) + "\n…\n" } ?? ""
        return lead + "[Cockpit] Die vollständige Nachricht (\(body.utf8.count) Bytes) ist für den Sitzungskanal "
            + "zu lang und liegt als Datei vor:\n\(file.path)\n"
            + "Lies die Datei vollständig mit deinem Lesewerkzeug; ihr Inhalt ist diese Nachricht, vom selben Absender."
    }

    /// What the file a short message names holds (`oversizeReference`), read only from `directory` and only a
    /// `peer-` file: the brief recovery takes it as the brief's words, so an arrived brief is not sent again.
    public static func referencedText(in record: String, directory: URL = oversizeDirectory) -> String? {
        let folder = directory.standardizedFileURL.path + "/"
        guard let path = record.split(whereSeparator: \.isNewline).map(String.init).first(where: {
            $0.hasPrefix(folder) && $0.hasSuffix(".txt") && !$0.contains("/..")
                && URL(fileURLWithPath: $0).lastPathComponent.hasPrefix("peer-")
                && URL(fileURLWithPath: $0).deletingLastPathComponent().standardizedFileURL.path + "/" == folder
        }) else { return nil }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    static func writeOversizeFile(_ body: String, messageID: String, in directory: URL, now: Date) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700,
        ])
        for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix("peer-") {
            let old = directory.appending(path: name)
            if let modified = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate, now.timeIntervalSince(modified) > oversizeRetention {
                try? manager.removeItem(at: old)
            }
        }
        let id = String(messageID.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" })
        let file = directory.appending(path: "peer-\(id.isEmpty ? UUID().uuidString.lowercased() : id).txt")
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(body.utf8))
            try handle.close()
        } catch {
            try? manager.removeItem(at: file)
            throw error
        }
        return file
    }
}
