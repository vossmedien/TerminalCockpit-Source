import Darwin
import Foundation

/// Local file-backed peer bus shared with `~/.local/bin/agent-bus` (TC#295).
/// Zero daemon, atomic file drops under `ExternalPeerBus/{peers,messages,cursors}` (0700/0600).
/// Exposing this through the MCP helper lets sandboxed Codex workers, Claude, OpenCode and
/// Antigravity exchange direct peer messages across isolated account homes.
public struct ExternalPeerBus: Sendable {
    public struct Peer: Codable, Equatable, Sendable {
        public let id: String
        public let provider: String
        public let role: String
        public let scope: String
        public let cwd: String
        public let pid: Int
        public let updatedAt: String
        public var alive: Bool?

        enum CodingKeys: String, CodingKey {
            case id, provider, role, scope, cwd, pid, alive
            case updatedAt = "updated_at"
        }
    }

    public struct Message: Codable, Equatable, Sendable {
        public let id: String
        public let ts: String
        public let from: String
        public let to: String
        public let topic: String
        public let body: String
    }

    public enum BusError: LocalizedError, Equatable {
        case invalidID(String)
        case emptyBody
        case bodyTooLong(Int)

        public var errorDescription: String? {
            switch self {
            case let .invalidID(value):
                "Ungültige Peer-ID „\(value)“ (erlaubt: 1–80 Zeichen A-Z, a-z, 0-9, ., _, -)."
            case .emptyBody:
                "Peer-Nachricht darf nicht leer sein."
            case let .bodyTooLong(limit):
                "Peer-Nachricht überschreitet das Limit von \(limit) Zeichen."
            }
        }
    }

    public static let maximumBodyLength = 8000
    public let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory ?? Self.defaultDirectory()
    }

    public static func defaultDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["AGENT_BUS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return realLoginHome()
            .appending(
                path: "Library/Application Support/Terminal Cockpit/ExternalPeerBus",
                directoryHint: .isDirectory,
            )
    }

    public static func isValidID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 80, !value.hasPrefix(".") else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57)
                || byte == 46 || byte == 95 || byte == 45
        }
    }

    public func register(
        id: String, role: String, provider: String, scope: String = "", cwd: String = "",
        pid: Int = Int(getppid()), now: Date = Date(),
    ) throws -> Peer {
        let valid = try validatedID(id)
        try ensureDirectories()
        let cleanProvider = Self.sanitizeLine(provider, limit: 40)
        let record = Peer(
            id: valid,
            provider: cleanProvider.isEmpty ? "unknown" : cleanProvider,
            role: Self.sanitizeLine(role, limit: 60),
            scope: Self.sanitizeLine(scope, limit: 200),
            cwd: Self.sanitizeLine(cwd, limit: 512),
            pid: pid,
            updatedAt: Self.isoTimestamp(now),
            alive: nil,
        )
        try writeJSON(record, to: peersDirectory.appending(path: "\(valid).json"))
        return record
    }

    public func peers() throws -> [Peer] {
        try ensureDirectories()
        let names = try sortedJSONNames(in: peersDirectory)
        return names.compactMap { name in
            let url = peersDirectory.appending(path: name)
            guard let data = try? Data(contentsOf: url),
                  var peer = try? JSONDecoder().decode(Peer.self, from: data)
            else { return nil }
            peer.alive = Self.isPIDAlive(peer.pid)
            return peer
        }
    }

    public func send(
        from sender: String, to recipient: String, topic: String = "", body: String, now: Date = Date(),
    ) throws -> Message {
        let validFrom = try validatedID(sender)
        let validTo = try validatedID(recipient)
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BusError.emptyBody }
        guard trimmed.count <= Self.maximumBodyLength else { throw BusError.bodyTooLong(Self.maximumBodyLength) }
        try ensureDirectories()
        let stamp = Self.isoTimestamp(now)
        let compact = stamp.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        let message = Message(
            id: "\(compact)-\(suffix)", ts: stamp, from: validFrom, to: validTo,
            topic: Self.sanitizeLine(topic, limit: 120), body: trimmed,
        )
        try writeJSON(message, to: messagesDirectory.appending(path: "\(message.id).json"))
        return message
    }

    public func inbox(
        for recipient: String, unread: Bool = true, markRead: Bool = false, limit: Int = 20,
    ) throws -> [Message] {
        let aid = try validatedID(recipient)
        try ensureDirectories()
        let cursor = unread ? loadCursor(for: aid) : ""
        let names = try sortedJSONNames(in: messagesDirectory)
        var collected: [Message] = []
        for name in names {
            let messageID = String(name.dropLast(5))
            if unread, !cursor.isEmpty, messageID <= cursor {
                continue
            }
            let url = messagesDirectory.appending(path: name)
            guard let data = try? Data(contentsOf: url),
                  let message = try? JSONDecoder().decode(Message.self, from: data)
            else { continue }
            if message.to == aid || message.to == "all", message.from != aid {
                collected.append(message)
            }
        }
        if limit > 0, collected.count > limit {
            collected = unread ? Array(collected.prefix(limit)) : Array(collected.suffix(limit))
        }
        if markRead, let last = collected.last {
            try saveCursor(last.id, for: aid)
        }
        return collected
    }

    public func acknowledge(for recipient: String, lastID: String) throws {
        let aid = try validatedID(recipient)
        let clean = lastID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 120, !clean.contains("/"), !clean.contains("\n") else {
            throw BusError.invalidID(lastID)
        }
        try ensureDirectories()
        try saveCursor(clean, for: aid)
    }
}

private extension ExternalPeerBus {
    var peersDirectory: URL {
        directory.appending(path: "peers", directoryHint: .isDirectory)
    }

    var messagesDirectory: URL {
        directory.appending(path: "messages", directoryHint: .isDirectory)
    }

    var cursorsDirectory: URL {
        directory.appending(path: "cursors", directoryHint: .isDirectory)
    }

    func validatedID(_ value: String) throws -> String {
        guard Self.isValidID(value) else { throw BusError.invalidID(value) }
        return value
    }

    func ensureDirectories() throws {
        let fm = FileManager.default
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        for folder in [directory, peersDirectory, messagesDirectory, cursorsDirectory] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attrs)
            try? fm.setAttributes(attrs, ofItemAtPath: folder.path)
        }
    }

    func sortedJSONNames(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
    }

    func loadCursor(for aid: String) -> String {
        let url = cursorsDirectory.appending(path: "\(aid).txt")
        return (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func saveCursor(_ lastID: String, for aid: String) throws {
        let destination = cursorsDirectory.appending(path: "\(aid).txt")
        try atomicWrite(Data((lastID + "\n").utf8), to: destination)
    }

    func writeJSON(_ value: some Encodable, to destination: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        try atomicWrite(data, to: destination)
    }

    func atomicWrite(_ data: Data, to destination: URL) throws {
        let temp = destination.deletingLastPathComponent().appending(path: ".tmp-\(UUID().uuidString)")
        try data.write(to: temp, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
    }

    static func realLoginHome() -> URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static func sanitizeLine(_ value: String, limit: Int) -> String {
        let folded = value
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return folded.count > limit ? String(folded.prefix(limit)) : folded
    }

    static func isPIDAlive(_ pid: Int) -> Bool {
        guard let target = pid_t(exactly: pid), target > 0 else { return false }
        return kill(target, 0) == 0 || errno == EPERM
    }

    /// Emits exact 6-digit microsecond UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SS.ffffffZ`) to match
    /// Python `agent-bus` lexical ordering identically.
    static func isoTimestamp(_ date: Date) -> String {
        let interval = date.timeIntervalSince1970
        let whole = floor(interval)
        let micros = min(999_999, max(0, Int(((interval - whole) * 1_000_000).rounded(.down))))
        var seconds = time_t(whole)
        var utc = tm()
        gmtime_r(&seconds, &utc)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%06dZ",
            utc.tm_year + 1900, utc.tm_mon + 1, utc.tm_mday,
            utc.tm_hour, utc.tm_min, utc.tm_sec, micros,
        )
    }
}
