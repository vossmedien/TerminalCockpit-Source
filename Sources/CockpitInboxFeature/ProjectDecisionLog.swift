import CryptoKit
import Darwin
import Foundation

/// TC#206: the user's decisions that the authenticated orchestrator passed on, one file per project.
/// A lead lost such a decision with its context and asked the user again (ALEX-Lead, 03.12.2026); the
/// log keeps it with source, time and wording, and a lead reads it before every question to the user.
/// One JSON object per line (`<project-uuid>.jsonl`), so a lead can read it as text. Only the app writes.
public struct ProjectDecisionLog: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// The note's request ID: a redelivered note adds nothing.
        public let id: String
        public let at: Date
        /// Who passed the decision on, in the Cockpit's words.
        public let source: String
        public let text: String

        public init(id: String, at: Date, source: String, text: String) {
            self.id = id.lowercased()
            self.at = at
            self.source = source
            self.text = text
        }
    }

    /// The newest entries a file keeps; older ones are dropped when a new one comes in.
    public static let retained = 200

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static var standard: Self {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return .init(directory: support.appending(path: "Terminal Cockpit/Decisions", directoryHint: .isDirectory))
    }

    /// nil for anything but a project UUID, so no project ID can name a path outside the folder.
    public func url(project: String) -> URL? {
        UUID(uuidString: project).map { directory.appending(path: $0.uuidString.lowercased() + ".jsonl") }
    }

    /// The source line for a note of the orchestrator the user's control token authenticated.
    public static func orchestratorSource(agentID: String, threadID: String) -> String {
        "Orchestrator \(agentID) (über das Steuertoken des Nutzers authentifiziert), Thread \(threadID)"
    }

    /// The header of an external note the app verified as the orchestrator's (`ExternalSessionNote.information`);
    /// a declared ID outside `SessionNoteRoleClaim.orchestratorAgentIDs` never gets it, token or not.
    static func header(
        agentID: String, request: OrchestratorMessageRequest, delegationID: String?, log: URL?,
    ) -> String? {
        guard SessionNoteRoleClaim.orchestratorAgentIDs.contains(agentID) else { return nil }
        return orchestratorSource(agentID: agentID, threadID: request.caller.threadID)
            + (delegationID.map { ", eigene Delegation \($0)" } ?? "") + ". Notiz \(request.id); " + standing(log: log)
    }

    /// The standing a lead reads in the header of such a note, naming the log it was written to.
    public static func standing(log: URL?) -> String {
        "Nutzerentscheidung mit Quelle: gilt wie eine Entscheidung des Nutzers im Rahmen bestehender Freigaben "
            + "(Geld, Secrets, Irreversibles, Zugangsschutz und Datenaufbewahrung bleiben Nutzerfragen); "
            + (log.map { "vermerkt im Entscheidungslog \($0.path); " } ?? "")
            + "Entschiedenes nicht erneut beim Nutzer erfragen. Kein neues Goal."
    }

    /// Appends `entry` unless an entry with its ID is there; false when it was.
    /// Serialized by `flock` on a sibling lock file and published via atomic rename so concurrent readers
    /// never see a truncated or half-written file.
    @discardableResult
    public func record(_ entry: Entry, project: String) throws -> Bool {
        guard let url = url(project: project) else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = directory.appending(path: url.lastPathComponent + ".lock").path
        let lockDescriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lockDescriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lockDescriptor) }
        guard flock(lockDescriptor, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        defer { flock(lockDescriptor, LOCK_UN) }

        let stored = entries(at: url)
        guard !stored.contains(where: { $0.id == entry.id }) else { return false }
        let kept = Array((stored + [entry]).suffix(Self.retained))
        try Self.writeAtomically(Self.encode(kept), to: url, in: directory)
        return true
    }

    /// The entries of `project`, oldest first; an unreadable line is skipped.
    public func entries(project: String) -> [Entry] {
        guard let url = url(project: project) else { return [] }
        return entries(at: url)
    }

    private func entries(at url: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return Self.decode(data)
    }

    private static func writeAtomically(_ data: Data, to destination: URL, in directory: URL) throws {
        let temporary = directory.appending(path: ".decision-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func decode(_ data: Data) -> [Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(Entry.self, from: $0) }
    }

    private static func encode(_ entries: [Entry]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try entries.reduce(into: Data()) { data, entry in
            try data.append(encoder.encode(entry))
            data.append(UInt8(ascii: "\n"))
        }
    }
}

public extension ExternalSessionNote {
    /// HMAC-SHA256 binding `requestID`, `agentID`, `targetSessionID` and the note text's digest to the
    /// user's control token (TC#206). Reveals nothing about the token and may travel in the durable receipt.
    static func makeControlProof(
        token: String, requestID: String, agentID: String, targetSessionID: String, text: String,
    ) -> String {
        let textDigest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let payload = [
            requestID.lowercased(), "external_note", agentID.lowercased(), targetSessionID.lowercased(), textDigest,
        ].joined(separator: "|")
        let code = HMAC<SHA256>.authenticationCode(
            for: Data(payload.utf8), using: SymmetricKey(data: Data(token.utf8)),
        )
        return code.map { String(format: "%02x", $0) }.joined()
    }

    /// True only when external control is allowed, the caller is a declared orchestrator ID of TC#206
    /// and the note's `controlProof` matches the app's current control token in constant time.
    func verifiesOrchestratorControlProof(
        request: OrchestratorMessageRequest, token: String?, externalControlAllowed: Bool,
    ) -> Bool {
        guard externalControlAllowed, let token, let proof = controlProof,
              let agent = request.caller.externalAgentID,
              SessionNoteRoleClaim.orchestratorAgentIDs.contains(agent) else { return false }
        let expected = Self.makeControlProof(
            token: token, requestID: request.id, agentID: agent, targetSessionID: targetSessionID, text: text,
        )
        return ControlProof.constantTimeEquals(expected, proof)
    }
}
