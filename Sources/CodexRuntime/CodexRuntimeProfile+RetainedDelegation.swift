import Foundation

extension CodexRuntimeProfile {
    /// Older retained orchestration servers predate the Cockpit tool overrides. Only this
    /// exact add-only configuration may reuse their saved launch binding.
    var withoutCockpitDelegationArguments: Self? {
        let baseKeys: Set = [
            "mcp_servers.terminal_cockpit.command",
            "mcp_servers.terminal_cockpit.enabled",
            "mcp_servers.terminal_cockpit.default_tools_approval_mode",
            "mcp_servers.terminal_cockpit.env.TERMINAL_COCKPIT_DELEGATION_INBOX",
            "mcp_servers.terminal_cockpit.env.TERMINAL_COCKPIT_ACCOUNT_ID",
        ]
        let sessionKey = "mcp_servers.terminal_cockpit.env.TERMINAL_COCKPIT_SESSION_ID"
        let keys = extraArguments.count == baseKeys.count * 2 ? baseKeys : baseKeys.union([sessionKey])
        guard extraArguments.count == keys.count * 2 else { return nil }
        var observed = Set<String>()
        for index in stride(from: 0, to: extraArguments.count, by: 2) {
            guard extraArguments[index] == "-c",
                  let key = extraArguments[index + 1].split(separator: "=", maxSplits: 1).first.map(String.init),
                  keys.contains(key), observed.insert(key).inserted else { return nil }
        }
        guard observed == keys else { return nil }
        var legacy = self
        legacy.extraArguments = []
        return legacy
    }

    /// A retained backend that predates session binding remains an authenticated original source.
    /// It cannot acquire the missing environment variable after launch, but it may still be read
    /// and controlled through its exact saved profile.
    var withoutCockpitDelegationSessionBinding: Self? {
        let key = "mcp_servers.terminal_cockpit.env.TERMINAL_COCKPIT_SESSION_ID"
        var result: [String] = []
        var removed = false
        var index = 0
        while index < extraArguments.count {
            guard extraArguments[index] == "-c", index + 1 < extraArguments.endIndex else { return nil }
            let configuration = extraArguments[index + 1]
            let configurationKey = configuration.split(separator: "=", maxSplits: 1).first.map(String.init)
            if configurationKey == key {
                guard !removed else { return nil }
                removed = true
            } else {
                result += [extraArguments[index], configuration]
            }
            index += 2
        }
        guard removed else { return nil }
        var legacy = self
        legacy.extraArguments = result
        return legacy
    }
}
