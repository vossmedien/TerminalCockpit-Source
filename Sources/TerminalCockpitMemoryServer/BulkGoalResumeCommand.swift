import CockpitInboxFeature
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// The existing helper's local operator CLI; no extra daemon or authorization layer.
enum BulkGoalResumeCommand {
    static let name = "bulk-resume-goals"
    static let usage = """
    TerminalCockpitMemoryServer bulk-resume-goals --request-id <UUID> --cwd <absolute-path> [--preview true|false]
    TerminalCockpitMemoryServer bulk-resume-goals --status <UUID>
    One sweep; no wait loop. Exit 3: admitted/in progress, 0: terminal, 1: refused/unknown, 2: invalid.
    Status is the complete durable JSON receipt, including every protected session.
    """

    static func run(_ arguments: [String], inbox: DelegationInbox = .standard) -> Int32 {
        do {
            let options = try options(arguments)
            let store = BulkGoalResumeInbox(inbox: inbox)
            let receipt: BulkGoalResumeReceipt
            if let id = options["status"] {
                guard options.count == 1 else { throw SessionReopenInboxError.invalid("status_exclusive") }
                receipt = try store.status(id: id)
            } else {
                guard let id = options["request-id"], let cwd = options["cwd"],
                      ["true", "false"].contains(options["preview"] ?? "false") else {
                    throw SessionReopenInboxError.invalid("required_options")
                }
                receipt = try store.submit(BulkGoalResumeRequest(
                    id: id, cwd: cwd, preview: options["preview"] == "true",
                ))
            }
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            guard let output = try String(bytes: encoder.encode(receipt), encoding: .utf8) else {
                throw SessionReopenInboxError.invalid("receipt_encoding")
            }
            print(output)
            let failed = receipt.items.contains { [.unknown, .refused].contains($0.outcome) }
            if receipt.phase == .unknown || failed {
                return 1
            }
            return receipt.phase == .finished ? 0 : 3
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n\(usage)\n".utf8))
            return 2
        }
    }

    private static func options(_ arguments: [String]) throws -> [String: String] {
        guard arguments.count.isMultiple(of: 2) else { throw SessionReopenInboxError.invalid("options") }
        var result: [String: String] = [:]
        for index in stride(from: 0, to: arguments.count, by: 2) {
            let key = arguments[index]
            guard ["--request-id", "--cwd", "--preview", "--status"].contains(key),
                  result[String(key.dropFirst(2))] == nil else {
                throw SessionReopenInboxError.invalid("options")
            }
            result[String(key.dropFirst(2))] = arguments[index + 1]
        }
        return result
    }
}
