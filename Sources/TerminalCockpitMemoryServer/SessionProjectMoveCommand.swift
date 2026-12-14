import CockpitInboxFeature
import CoreDomain
import Darwin
import Foundation
import ProjectFeature

/// Queues an exact existing-session move; only the app performs native and project changes.
enum SessionProjectMoveCommand {
    static let name = "session-project-move"
    static let usage = """
    Usage:
      TerminalCockpitMemoryServer session-project-move --request <JSON-Datei> [--wait 0..60]
      TerminalCockpitMemoryServer session-project-move --status <Auftrags-UUID>
    JSON: SessionProjectMoveRequest mit id, vollständiger source-Bindung und destination.
    IDs in source/destination/runtime verwenden die Domainform {"rawValue":"<UUID>"}.
    Exit 0: verschoben · 1: abgelehnt/ungeklärt · 2: ungültig · 3: wartet/läuft.
    """

    static func run(_ arguments: [String], inbox: DelegationInbox = .standard) -> Int32 {
        do {
            let options = try options(arguments)
            let store = SessionProjectMoveInbox(inbox: inbox)
            if let id = options["status"] {
                guard options.count == 1 else { throw SessionProjectMoveInboxError.invalid("status_is_exclusive") }
                return try report(store.status(id: id))
            }
            guard let path = options["request"], !path.isEmpty,
                  let wait = Int(options["wait"] ?? "0"), (0 ... 60).contains(wait) else {
                throw SessionProjectMoveInboxError.invalid("request_or_wait")
            }
            let request = try SessionProjectMoveControlRequest(move: decodeMove(readRequest(path)))
            var receipt = try store.submit(request)
            let deadline = Date().addingTimeInterval(TimeInterval(wait))
            while [.queued, .moving].contains(receipt.phase), Date() < deadline {
                Thread.sleep(forTimeInterval: min(1, max(0, deadline.timeIntervalSinceNow)))
                receipt = try store.status(id: request.id)
            }
            return try report(receipt)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n\(usage)\n".utf8))
            return 2
        }
    }

    /// Shared by CLI and MCP; decoding never bypasses the domain's boundary validation.
    static func decodeMove(_ data: Data) throws -> SessionProjectMoveRequest {
        guard data.count <= 65536 else { throw SessionProjectMoveInboxError.invalid("request_size") }
        let move = try JSONDecoder().decode(SessionProjectMoveRequest.self, from: data)
        try move.validate()
        return move
    }

    private static func readRequest(_ path: String) throws -> Data {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw SessionProjectMoveInboxError.invalid("request_file") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw SessionProjectMoveInboxError.invalid("request_file")
        }
        return try handle.read(upToCount: 65537) ?? Data()
    }

    private static func report(_ receipt: SessionProjectMoveReceipt) throws -> Int32 {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try print(String(bytes: encoder.encode(receipt), encoding: .utf8) ?? "")
        switch receipt.phase {
        case .moved: return 0
        case .refused, .unknown: return 1
        case .queued, .moving: return 3
        }
    }

    private static func options(_ arguments: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            guard ["--request", "--status", "--wait"].contains(key), index + 1 < arguments.count else {
                throw SessionProjectMoveInboxError.invalid("option")
            }
            let name = String(key.dropFirst(2))
            guard result[name] == nil else { throw SessionProjectMoveInboxError.invalid("duplicate_option") }
            result[name] = arguments[index + 1]; index += 2
        }
        return result
    }
}
