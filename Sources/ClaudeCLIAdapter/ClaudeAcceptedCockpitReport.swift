import CoreDomain
import CryptoKit
import Darwin
import Foundation

/// Read-only evidence of an original successful tool call, its actual result and native Goal end.
/// This adapter never creates a report, grants authority, or changes the transcript.
public struct ClaudeAcceptedCockpitReport: Sendable {
    public let outcome: DelegationOutcome
    public let summary: String
    public let path: String
    public let nextStep: String
    public let acknowledgedAt: String
    public let recordDigests: [String]
    private let sourceURL: URL
    private let sourceStamp: String

    public enum Failure: Error { case sourceUnavailable, changedSource, invalidEvidence, unfinished }

    public var sourceUnchanged: Bool {
        (try? Self.stamp(sourceURL)) == sourceStamp
    }

    public static func legacySourceURL(path: String, thread: String, workingDirectory: String) throws -> URL {
        guard let id = UUID(uuidString: thread) else { throw Failure.invalidEvidence }
        // The first recovery case used the original default store. Other configuration roots need
        // an independently proven mapping; this never switches or falls back to a current account.
        let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude")
        let known = ClaudeTranscriptStore.transcriptURL(
            sessionID: id, workingDirectory: URL(fileURLWithPath: workingDirectory), configurationDirectory: root,
        )
        let supplied = URL(fileURLWithPath: path)
        guard supplied.standardizedFileURL == known.standardizedFileURL,
              supplied.resolvingSymlinksInPath() == supplied.standardizedFileURL else {
            throw Failure.sourceUnavailable
        }
        return supplied
    }

    public static func read(
        from url: URL, delegationID: String, threadID: String, workingDirectory: String, goal: String,
        transcriptDigest: String, recordIDs: [UUID], toolUseID: String,
    ) throws -> Self {
        let before = try stamp(url)
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.sourceUnavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        // The existing wide transcript bound covers this legacy case. Larger history stays held;
        // streaming a pinned record range is the upgrade path, never a partial tail as proof.
        let limit = ClaudeTranscript.oversizedLineTailBytes
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count == Int(info.st_size),
              digest(data) == transcriptDigest, try stamp(url) == before else { throw Failure.changedSource }
        let records = try data.split(separator: 10).map { bytes -> Record in
            let raw = Data(bytes)
            guard let object = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                throw Failure.invalidEvidence
            }
            return Record(bytes: raw, object: object)
        }
        return try extract(
            records, data: data, url: url, stamp: before,
            binding: .init(
                delegation: delegationID,
                thread: threadID,
                cwd: workingDirectory,
                goal: goal,
                ids: recordIDs,
                toolUse: toolUseID,
            ),
        )
    }

    private struct Binding {
        let delegation: String
        let thread: String
        let cwd: String
        let goal: String
        let ids: [UUID]
        let toolUse: String
    }

    private struct Record {
        let bytes: Data
        let object: [String: Any]
        var id: String? {
            object["uuid"] as? String
        }

        var message: [String: Any] {
            object["message"] as? [String: Any] ?? [:]
        }

        var content: [[String: Any]] {
            message["content"] as? [[String: Any]] ?? []
        }

        var genuineAssistant: Bool {
            guard object["type"] as? String == "assistant", message["role"] as? String == "assistant",
                  let model = message["model"] as? String, !model.isEmpty else { return false }
            return model != "<synthetic>"
        }

        func matches(thread: String, cwd: String) -> Bool {
            object["isSidechain"] as? Bool == false && object["sessionId"] as? String == thread
                && (object["session_id"] == nil || object["session_id"] as? String == thread)
                && object["cwd"] as? String == cwd
        }
    }

    private static func extract(
        _ records: [Record], data: Data, url: URL, stamp: String, binding: Binding,
    ) throws -> Self {
        let delegation = binding.delegation, thread = binding.thread, cwd = binding.cwd
        let goal = binding.goal, ids = binding.ids, toolUse = binding.toolUse
        guard ids.count == 3, Set(ids).count == 3 else { throw Failure.invalidEvidence }
        let selected = try ids.map { id -> Record in
            let matches = records.filter { $0.id?.lowercased() == id.uuidString.lowercased() }
            guard matches.count == 1, let record = matches.first, record.matches(thread: thread, cwd: cwd) else {
                throw Failure.invalidEvidence
            }
            return record
        }
        let call = selected[0], result = selected[1], ended = selected[2]
        let calls = records.flatMap { record -> [[String: Any]] in
            guard record.genuineAssistant, record.object["isSidechain"] as? Bool != true else { return [] }
            return record.content.filter { isReport($0, delegation: delegation) }
        }
        guard calls.count == 1, calls[0]["id"] as? String == toolUse,
              call.genuineAssistant,
              let input = call.content.first(where: { isReport($0, delegation: delegation) })?["input"]
              as? [String: Any], let status = input["status"] as? String,
              let outcome = DelegationOutcome(reported: status),
              result.object["type"] as? String == "user", result.message["role"] as? String == "user",
              result.object["parentUuid"] as? String == call.id,
              result.object["sourceToolAssistantUUID"] as? String == call.id,
              descends(ended, from: result, records: records) else { throw Failure.invalidEvidence }
        let acknowledgement = try acknowledgedResult(result, toolUse: toolUse, delegation: delegation, outcome: outcome)
        try requireChronology([call, result, ended])
        try requireEnded(ended, data: data, goal: goal)
        return try Self(
            outcome: outcome, summary: field(input, "summary"), path: field(input, "path"),
            nextStep: field(input, "next_step"), acknowledgedAt: acknowledgement,
            recordDigests: selected.map { digest($0.bytes) }, sourceURL: url, sourceStamp: stamp,
        )
    }

    private static func requireChronology(_ records: [Record]) throws {
        let dates = records.compactMap { ($0.object["timestamp"] as? String)
            .flatMap { ClaudeTranscriptDate.parse($0, allowsWholeSeconds: true) }
        }
        guard dates.count == 3, dates[0] <= dates[1], dates[1] <= dates[2] else { throw Failure.invalidEvidence }
    }

    private static func isReport(_ item: [String: Any], delegation: String) -> Bool {
        let name = item["name"] as? String ?? ""
        return item["type"] as? String == "tool_use" && (name == "cockpit_report" || name.hasSuffix("__cockpit_report"))
            && (item["input"] as? [String: Any])?["delegation_id"] as? String == delegation
    }

    private static func acknowledgedResult(
        _ record: Record, toolUse: String, delegation: String, outcome: DelegationOutcome,
    ) throws -> String {
        let results = record.content.filter { $0["type"] as? String == "tool_result"
            && $0["tool_use_id"] as? String == toolUse
        }
        guard results.count == 1, let result = results.first,
              result["is_error"] == nil || result["is_error"] as? Bool == false else {
            throw Failure.invalidEvidence
        }
        let text = result["content"] as? String ?? (result["content"] as? [[String: Any]] ?? [])
            .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        let prefix = "Ergebnis (\(outcome.title)) für \(delegation) ist beim Orchestrator;"
        guard text.hasPrefix(prefix), text.contains("Melde dieses Ergebnis nicht noch einmal."),
              let timestamp = record.object["timestamp"] as? String,
              ClaudeTranscriptDate.parse(timestamp, allowsWholeSeconds: true) != nil else {
            throw Failure.invalidEvidence
        }
        return timestamp
    }

    private static func requireEnded(_ record: Record, data: Data, goal: String) throws {
        let attachment = record.object["attachment"] as? [String: Any] ?? [:]
        let transcript = ClaudeTranscript.parse(data, revision: digest(data))
        guard record.object["type"] as? String == "attachment", attachment["type"] as? String == "goal_status",
              attachment["met"] as? Bool == true, attachment["sentinel"] as? Bool != true,
              attachment["condition"] as? String == goal, transcript.achievedGoal == goal,
              !transcript.hasActiveGoal, !transcript.isWorking, !transcript.isGoalPaused,
              transcript.pendingToolUseAt == nil, transcript.pendingQuestion == nil,
              transcript.backgroundTaskStarts.isEmpty, transcript.subagentStarts.isEmpty else {
            throw Failure.unfinished
        }
    }

    private static func descends(_ child: Record, from parent: Record, records: [Record]) -> Bool {
        var ancestors: [String: String] = [:]
        for record in records {
            if let id = record.id, let previous = record.object["parentUuid"] as? String {
                guard ancestors[id] == nil else { return false }
                ancestors[id] = previous
            }
        }
        var seen = Set<String>(), current = child.id
        while let id = current, seen.insert(id).inserted {
            if id == parent.id {
                return true
            }
            current = ancestors[id]
        }
        return false
    }

    private static func field(_ input: [String: Any], _ name: String) throws -> String {
        guard let value = input[name] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.invalidEvidence
        }
        return value
    }
}

private extension ClaudeAcceptedCockpitReport {
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func stamp(_ url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let inode = attributes[.systemFileNumber] as? NSNumber, let size = attributes[.size] as? NSNumber,
              let date = attributes[.modificationDate] as? Date else { throw Failure.sourceUnavailable }
        return "\(inode):\(size):\(date.timeIntervalSince1970)"
    }
}
