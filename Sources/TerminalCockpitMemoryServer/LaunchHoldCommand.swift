import CockpitInboxFeature
import Foundation

/// The local operator's release of the app-start hold (AC-S5). Same boundary as `session-stop`: the
/// helper CLI as `local-cli` (`RuntimeSwitchCommand.admitLocalCLI`). No MCP tool: the hold is app-wide, a worker may
/// not release it, and the catalog
/// budget (`ToolCatalogBudgetTests`) has no room for a tool only the operator uses.
enum LaunchHoldCommand {
    static let name = "launch-hold"

    static let usage = """
    Usage:
      TerminalCockpitMemoryServer launch-hold --status
      TerminalCockpitMemoryServer launch-hold --status --request-id <UUID>
      TerminalCockpitMemoryServer launch-hold --release all|safe|held_work --request-id <UUID> [--wait 0..60]
    \(RuntimeSwitchCommand.controlRule)
    Exit 0: freigegeben bzw. Status gelesen · 1: abgelehnt · 2: ungültig · 3: wartet.
    """

    static func run(
        _ arguments: [String], inbox: DelegationInbox = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) -> Int32 {
        guard let options = parsedOptions(arguments) else { return fail("Ungültige Option") }
        let store = LaunchHoldInbox(inbox: inbox)
        do {
            if options["status"] != nil {
                guard options["release"] == nil, options["wait"] == nil else { return fail("--status ist exklusiv") }
                guard let id = options["request-id"] else {
                    try printJSON(store.readStatus().map(LaunchHoldInbox.json) ?? Data(#"{"state":"unknown"}"#.utf8))
                    return 0
                }
                return try report(store.receipt(id: id))
            }
            guard let mode = options["release"].flatMap(LaunchHoldMode.init(rawValue:)),
                  let id = options["request-id"] else { return fail("--release und --request-id nötig") }
            guard let wait = Int(options["wait"] ?? "0"), (0 ... 60).contains(wait) else {
                return fail("--wait muss 0..60 sein")
            }
            var receipt = try store.submit(RuntimeSwitchCommand.admitLocalCLI(inbox: inbox, environment: environment) {
                try LaunchHoldRequest(id: id, mode: mode, agentID: LaunchHoldRequest.localOperatorID, origin: $0)
            })
            let deadline = Date().addingTimeInterval(TimeInterval(wait))
            while receipt.phase == .queued, Date() < deadline {
                Thread.sleep(forTimeInterval: 1)
                receipt = try store.receipt(id: receipt.request.id)
            }
            return try report(receipt)
        } catch {
            return fail(error.localizedDescription)
        }
    }

    private static func report(_ receipt: LaunchHoldReceipt) throws -> Int32 {
        try printJSON(LaunchHoldInbox.json(receipt))
        switch receipt.phase {
        case .applied: return 0
        case .rejected: return 1
        case .queued: return 3
        }
    }

    private static func printJSON(_ data: Data) throws {
        print(String(bytes: data, encoding: .utf8) ?? "")
    }

    /// `--status` takes no value; every other option takes exactly one.
    private static func parsedOptions(_ arguments: [String]) -> [String: String]? {
        var options: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            let name = String(key.dropFirst(2))
            guard key.hasPrefix("--"), options[name] == nil,
                  ["status", "release", "request-id", "wait"].contains(name) else { return nil }
            if name == "status" {
                options[name] = ""
                index += 1
                continue
            }
            guard index + 1 < arguments.count else { return nil }
            options[name] = arguments[index + 1]
            index += 2
        }
        return options
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(message)\n\(usage)\n".utf8))
        return 2
    }
}
