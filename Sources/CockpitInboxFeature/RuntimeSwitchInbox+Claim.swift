import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

public enum RuntimeControlInboxError: LocalizedError {
    case invalid, conflict, busy

    public var errorDescription: String? {
        switch self {
        case .invalid: "INVALID_ARGUMENT: runtime control request_id or payload."
        case .conflict: "REQUEST_CONFLICT: request_id already belongs to another control intent."
        case .busy: "REQUEST_BUSY: retry the same request_id."
        }
    }
}

/// Who wrote the steering request stored under one ID. Agents make up request IDs and those collide
/// (17 goal requests named `3f6b2a1e-…` in one inbox, 06.12.2026), so a receipt answers only its writer.
public struct RuntimeControlRequester: Equatable, Sendable {
    /// The written origin; `.legacy` when the file names none or cannot be read, which owns nothing.
    public let origin: ControlOrigin
    /// The external agent an operator-only kind names instead of an origin (stop release, reserve).
    public let agent: String?

    /// The external agent that wrote the request, by its origin or its named agent; nil for a tile or the app.
    public var externalAgent: String? {
        if case let .external(writer, _) = origin {
            return writer
        }
        return agent
    }
}

private struct StoredRuntimeControlRequester: Decodable {
    let origin: ControlOrigin?
    let agent: String?
}

public extension DelegationInbox {
    /// The writer of the request stored under `id`, of whichever control kind; nil when none is stored.
    func runtimeControlRequester(_ id: String) -> RuntimeControlRequester? {
        guard Self.validRuntimeControlID(id) else { return nil }
        for prefix in Self.runtimeControlPrefixes where runtimeControlFileExists("\(prefix)\(id).json") {
            let stored = (try? runtimeControlData("\(prefix)\(id).json")).flatMap {
                try? JSONDecoder().decode(StoredRuntimeControlRequester.self, from: $0)
            }
            return .init(origin: stored?.origin ?? .legacy, agent: stored?.agent)
        }
        return nil
    }
}

extension DelegationInbox {
    static let runtimeControlPrefixes = [
        "runtime-switch-request-", "session-goal-request-", dialogAnswerPrefix, projectStopReleasePrefix,
        accountReservePrefix,
    ]

    func submitRuntimeControl(_ request: some Encodable, id: String, prefix: String) throws {
        let intent = try runtimeControlIntent(request)
        try runtimeControlLocked {
            guard Self.validRuntimeControlID(id) else { throw RuntimeControlInboxError.invalid }
            let name = "\(prefix)\(id).json"
            // All control kinds share one result file per ID; an ID belongs to exactly one kind.
            guard !Self.runtimeControlPrefixes.contains(where: {
                $0 != prefix && runtimeControlFileExists("\($0)\(id).json")
            }) else { throw RuntimeControlInboxError.conflict }
            if let data = try runtimeControlData(name) {
                guard try Self.runtimeControlIntent(data) == intent else { throw RuntimeControlInboxError.conflict }
                return
            }
            guard !runtimeControlResultExists(id) else { throw RuntimeControlInboxError.conflict }
            try runtimeControlWrite(request, name: name)
        }
    }

    func pendingRuntimeControls<Value: Decodable>(prefix: String) -> [Value] {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }.compactMap { name in
            let id = String(name.dropFirst(prefix.count).dropLast(5))
            guard Self.validRuntimeControlID(id), !runtimeControlResultExists(id),
                  let data = try? runtimeControlData(name),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["id"] as? String == id else { return nil }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(Value.self, from: data)
        }
    }

    func claimRuntimeControl(_ request: some Encodable, id: String, prefix: String) throws -> Bool {
        let intent = try runtimeControlIntent(request)
        return try runtimeControlLocked {
            guard Self.validRuntimeControlID(id),
                  let original = try runtimeControlData("\(prefix)\(id).json"),
                  try Self.runtimeControlIntent(original) == intent else { throw RuntimeControlInboxError.conflict }
            guard !runtimeControlResultExists(id) else { return false }
            // The existing result file is the claim. Retain the original request; never replay this marker.
            // It reads `running` while this process lives and `unknown` once it ended without a result.
            try runtimeControlWrite(Self.runningRuntimeControl(id), name: "runtime-switch-result-\(id).json")
            return true
        }
    }

    func recordRuntimeControl(_ result: RuntimeSwitchResult) throws {
        guard Self.validRuntimeControlID(result.requestID) else { throw RuntimeControlInboxError.invalid }
        try runtimeControlLocked(waitForLock: true) {
            try runtimeControlWrite(result, name: "runtime-switch-result-\(result.requestID).json")
        }
    }

    func runtimeControlWaiting(_ id: String, prefix: String) -> Bool {
        Self.validRuntimeControlID(id) && !runtimeControlResultExists(id)
            && runtimeControlFileExists("\(prefix)\(id).json")
    }

    func runtimeControlResult(_ id: String) -> RuntimeSwitchResult? {
        guard Self.validRuntimeControlID(id), runtimeControlResultExists(id) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? runtimeControlData("runtime-switch-result-\(id).json"),
              let result = try? decoder.decode(RuntimeSwitchResult.self, from: data), result.requestID == id
        else { return Self.unknownRuntimeControl(id) }
        // A claim whose result write failed would otherwise read `running` for the app's lifetime.
        if result.phase == .running,
           result.claimant?.isAlive != true || Date().timeIntervalSince(result.finishedAt) > Self.runningLimit {
            return Self.unknownRuntimeControl(id)
        }
        return result
    }

    private func runtimeControlResultExists(_ id: String) -> Bool {
        runtimeControlFileExists("runtime-switch-result-\(id).json")
    }

    private func runtimeControlFileExists(_ name: String) -> Bool {
        var metadata = stat()
        return lstat(directory.appending(path: name).path, &metadata) == 0
    }

    /// Longer than any control effect (a coordinator handover takes seconds to minutes).
    static let runningLimit: TimeInterval = 30 * 60

    private static func runningRuntimeControl(_ id: String) -> RuntimeSwitchResult {
        .init(
            requestID: id, applied: 0, total: 0,
            lines: ["Wird von der App ausgeführt; Ergebnis folgt unter derselben ID."],
            phase: .running, claimant: .current(),
        )
    }

    private static func unknownRuntimeControl(_ id: String) -> RuntimeSwitchResult {
        .init(
            requestID: id, applied: 0, total: 0,
            lines: ["Originalausgang ungeklärt; Auftrag bleibt erhalten und wird nicht automatisch wiederholt."],
            phase: .unknown,
        )
    }

    private static func validRuntimeControlID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 80
            && id.utf8.allSatisfy { (48 ... 57).contains($0) || (65 ... 90).contains($0)
                || (97 ... 122).contains($0) || $0 == 45 || $0 == 95
            }
    }

    private func runtimeControlIntent(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        return try Self.runtimeControlIntent(encoder.encode(value))
    }

    private static func runtimeControlIntent(_ data: Data) throws -> Data {
        guard data.count <= 65536,
              var object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw RuntimeControlInboxError.invalid }
        object.removeValue(forKey: "createdAt")
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func runtimeControlData(_ name: String) throws -> Data? {
        let file = directory.appending(path: name)
        guard runtimeControlFileExists(name) else { return nil }
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw RuntimeControlInboxError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 65537) ?? Data()
        guard data.count <= 65536 else { throw RuntimeControlInboxError.invalid }
        return data
    }

    private func runtimeControlWrite(_ value: some Encodable, name: String) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let bytes = try encoder.encode(value)
        guard bytes.count <= 65536 else { throw RuntimeControlInboxError.invalid }
        let temporary = directory.appending(path: ".runtime-control-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw RuntimeControlInboxError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: bytes); try handle.synchronize()
        guard rename(temporary.path, directory.appending(path: name).path) == 0
        else { throw RuntimeControlInboxError.busy }
        let directoryDescriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryDescriptor >= 0 else { throw RuntimeControlInboxError.busy }
        defer { close(directoryDescriptor) }
        guard fsync(directoryDescriptor) == 0 else { throw RuntimeControlInboxError.busy }
    }

    private func runtimeControlLocked<T>(waitForLock: Bool = false, _ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(
            directory.appending(path: "runtime-control.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            0o600,
        )
        guard descriptor >= 0 else { throw RuntimeControlInboxError.busy }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | (waitForLock ? 0 : LOCK_NB)) == 0
        else { throw RuntimeControlInboxError.busy }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }
}
