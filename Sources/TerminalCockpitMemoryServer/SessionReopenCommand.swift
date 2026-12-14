import CockpitInboxFeature
import Foundation
import ProjectFeature

/// Queues a durable, exact-bound reopen as `local-cli` (`RuntimeSwitchCommand.admitLocalCLI`). The
/// Cockpit performs authorization and effects.
enum SessionReopenCommand {
    static let name = "session-reopen"

    static let usage = """
    Usage:
      TerminalCockpitMemoryServer session-reopen --session <Kachel-UUID> --account <Account-UUID>
          --thread <native-thread-id> --cwd <exakter-alter-Pfad> --request-id <UUID>
          [--repair-directory <existierender-Pfad>]
          [--release-session-latch true|false] [--wait 0..60]
      TerminalCockpitMemoryServer session-reopen --status <Auftrags-UUID>
      TerminalCockpitMemoryServer session-resume-goal --session <UUID> --account <UUID>
          --thread <native-thread-id> --cwd <exakter-Pfad> --request-id <UUID>
          --goal-created-at <Unix-Sekunden> --goal-objective-sha256 <SHA256> [--wait 0..60]
      TerminalCockpitMemoryServer session-resume-goal --status <Auftrags-UUID>
    \(RuntimeSwitchCommand.controlRule)
    Exit 0: geöffnet/No-op · 1: fehlgeschlagen/ungeklärt · 2: ungültig · 3: wartet/läuft.
    """

    static func run(
        _ arguments: [String], inbox: DelegationInbox = .standard, resumesGoal: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) -> Int32 {
        let parsed = parsedOptions(arguments)
        if let error = parsed.error {
            return fail(error)
        }
        let options = parsed.options
        let store = SessionReopenInbox(inbox: inbox, resumesGoal: resumesGoal)
        if let id = options["status"] {
            guard options.count == 1 else { return fail("--status ist exklusiv") }
            return report(id, store: store)
        }
        guard let wait = Int(options["wait"] ?? "0"), (0 ... 60).contains(wait) else {
            return fail("--wait muss 0..60 sein")
        }
        do {
            let request = try RuntimeSwitchCommand.admitLocalCLI(inbox: inbox, environment: environment) {
                try makeRequest(options, resumesGoal: resumesGoal, origin: $0)
            }
            _ = try store.submit(request)
            let deadline = Date().addingTimeInterval(TimeInterval(wait))
            while Date() < deadline {
                let receipt = try store.status(id: request.id)
                if [.opened, .noOp, .refused, .unknown].contains(receipt.phase) {
                    break
                }
                Thread.sleep(forTimeInterval: 1)
            }
            return report(request.id, store: store)
        } catch {
            return fail(error.localizedDescription)
        }
    }

    private static func makeRequest(
        _ options: [String: String], resumesGoal: Bool, origin: ControlOrigin,
    ) throws -> SessionReopenRequest {
        guard let session = options["session"], let account = options["account"],
              let thread = options["thread"], let id = options["request-id"], let cwd = options["cwd"],
              ["true", "false"].contains(options["release-session-latch"] ?? "false") else {
            throw SessionReopenInboxError.invalid("required_options")
        }
        let request = try SessionReopenRequest(
            id: id, sessionID: session, accountID: account,
            expectedThreadID: thread, expectedWorkingDirectory: cwd,
            repairDirectory: options["repair-directory"],
            releaseSessionLatch: options["release-session-latch"] == "true", origin: origin,
        )
        if resumesGoal {
            guard let createdAt = options["goal-created-at"].flatMap(Int64.init),
                  let digest = options["goal-objective-sha256"] else {
                throw SessionReopenInboxError.invalid("resume_goal_binding")
            }
            return try request.resumingGoal(createdAt: createdAt, objectiveSHA256: digest)
        }
        guard options["goal-created-at"] == nil, options["goal-objective-sha256"] == nil else {
            throw SessionReopenInboxError.invalid("reopen_goal_options")
        }
        return request
    }

    private static func report(_ id: String, store: SessionReopenInbox) -> Int32 {
        do {
            let receipt = try store.status(id: id)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try print(String(bytes: encoder.encode(receipt), encoding: .utf8) ?? "")
            switch receipt.phase {
            case .opened, .noOp:
                return 0
            case .refused, .unknown:
                return 1
            case .queued, .opening:
                return 3
            }
        } catch {
            return fail(error.localizedDescription)
        }
    }

    private static func parsedOptions(_ arguments: [String]) -> (options: [String: String], error: String?) {
        var options: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            let name = String(key.dropFirst(2))
            guard key.hasPrefix("--"), index + 1 < arguments.count, options[name] == nil else {
                return ([:], "Ungültige Option: \(key)")
            }
            options[name] = arguments[index + 1]
            index += 2
        }
        let allowed: Set = [
            "session",
            "account",
            "thread",
            "request-id",
            "wait",
            "status",
            "cwd",
            "repair-directory",
            "release-session-latch", "goal-created-at", "goal-objective-sha256",
        ]
        return options.keys.allSatisfy(allowed.contains) ? (options, nil) : ([:], "Unbekannte Option")
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(message)\n\(usage)\n".utf8))
        return 2
    }
}
