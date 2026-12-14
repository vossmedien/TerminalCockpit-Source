import CockpitInboxFeature
import Foundation
import ProjectFeature

/// Queues a durable, single-tile stop as `local-cli` (`RuntimeSwitchCommand.admitLocalCLI`). The
/// Cockpit performs authorization and effects.
enum SessionStopCommand {
    static let name = "session-stop"

    static let usage = """
    Usage:
      TerminalCockpitMemoryServer session-stop --session <Kachel-UUID> --account <Account-UUID>
          --thread <native-thread-id|none> --request-id <UUID> [--wait 0..60]
      TerminalCockpitMemoryServer session-stop --status <Auftrags-UUID>
      TerminalCockpitMemoryServer session-close --session <Kachel-UUID> --account <Account-UUID>
          --thread <native-thread-id|none> --request-id <UUID> [--wait 0..60]
      TerminalCockpitMemoryServer session-close --status <Auftrags-UUID>
    \(RuntimeSwitchCommand.controlRule)
    Exit 0: gestoppt · 1: fehlgeschlagen/ungeklärt · 2: ungültig · 3: wartet/läuft.
    """

    static func run(
        _ arguments: [String], inbox: DelegationInbox = .standard, closesTile: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) -> Int32 {
        let parsed = parsedOptions(arguments)
        if let error = parsed.error {
            return fail(error)
        }
        let options = parsed.options
        let store = SessionStopInbox(inbox: inbox)
        if let id = options["status"] {
            guard options.count == 1 else { return fail("--status ist exklusiv") }
            return report(id, store: store)
        }
        guard let session = options["session"], let account = options["account"],
              let requestedThread = options["thread"],
              let requestID = options["request-id"],
              options.count == 4 || options.count == 5 else { return fail("Pflichtoption fehlt") }
        guard let wait = Int(options["wait"] ?? "0"), (0 ... 60).contains(wait) else {
            return fail("--wait muss 0..60 sein")
        }
        do {
            let request = try RuntimeSwitchCommand.admitLocalCLI(inbox: inbox, environment: environment) {
                try SessionStopRequest(
                    id: requestID, sessionID: session, accountID: account,
                    expectedThreadID: requestedThread == "none" ? nil : requestedThread,
                    closesTile: closesTile, origin: $0,
                )
            }
            _ = try store.submit(request)
            let deadline = Date().addingTimeInterval(TimeInterval(wait))
            while Date() < deadline {
                let receipt = try store.status(id: request.id)
                if [.stopped, .closed, .failed, .unknown].contains(receipt.phase) {
                    break
                }
                Thread.sleep(forTimeInterval: 1)
            }
            return report(request.id, store: store)
        } catch {
            return fail(error.localizedDescription)
        }
    }

    private static func report(_ id: String, store: SessionStopInbox) -> Int32 {
        do {
            let receipt = try store.status(id: id)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try print(String(bytes: encoder.encode(receipt), encoding: .utf8) ?? "")
            switch receipt.phase {
            case .stopped, .closed:
                return 0
            case .failed, .unknown:
                return 1
            case .queued, .stopping:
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
        let allowed: Set = ["session", "account", "thread", "request-id", "wait", "status"]
        return options.keys.allSatisfy(allowed.contains) ? (options, nil) : ([:], "Unbekannte Option")
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(message)\n\(usage)\n".utf8))
        return 2
    }
}
