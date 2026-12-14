import Darwin
import Foundation
import TerminalAPI

/// Read-only OS checks used around a host `reopen`; no observation starts or signals a process.
public enum RetainedTerminalProcessInspection {
    public enum Kind: Equatable, Sendable {
        case managedRemote
        case legacyLocal
        case claudeAPI
    }

    public static func kind(of expected: RetainedTerminalProcess) -> Kind? {
        guard TerminalProcessIdentity.capture(expected.identity.processIdentifier) == expected.identity,
              workingDirectory(of: expected.identity.processIdentifier) == expected.workingDirectory,
              let arguments = arguments(of: expected.identity.processIdentifier)
        else { return nil }
        return kind(of: arguments, expected: expected)
    }

    public static func matches(_ expected: RetainedTerminalProcess) -> Bool {
        kind(of: expected) != nil
    }

    /// A stable host key is not proof that a retained TUI still targets its current backend.
    static func matchesRemoteLaunch(_ arguments: [String], requested: [String]) -> Bool {
        guard let endpoint = remoteEndpoint(requested),
              let resume = requested.firstIndex(of: "resume"), resume + 1 < requested.count
        else { return false }
        return remoteEndpoint(arguments) == endpoint
            && matchesRemoteResume(arguments, threadID: requested[resume + 1])
    }

    static func remoteEndpoint(_ arguments: [String]) -> String? {
        let flags = arguments.indices.filter {
            arguments[$0] == "--remote" || arguments[$0].hasPrefix("--remote=")
        }
        guard flags.count == 1, let index = flags.first else { return nil }
        let endpoint = arguments[index] == "--remote"
            ? (index + 1 < arguments.count ? arguments[index + 1] : "")
            : String(arguments[index].dropFirst("--remote=".count))
        return endpoint.hasPrefix("ws://") || endpoint.hasPrefix("wss://") ? endpoint : nil
    }

    static func kind(of arguments: [String], expected: RetainedTerminalProcess) -> Kind? {
        if case let .claudeAPI(snapshot) = expected.provenance {
            // A failed API proof must never fall through to Codex classification.
            guard let accountID = expected.accountID,
                  !accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !expected.resumedThreadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  snapshot.first?.isEmpty == false,
                  arguments.elementsEqual(snapshot, by: { $0.utf8.elementsEqual($1.utf8) }) else { return nil }
            return .claudeAPI
        }
        if matchesRemoteResume(arguments, threadID: expected.resumedThreadID) {
            return .managedRemote
        }
        guard let accountID = expected.accountID,
              matchesLegacyResume(
                  arguments, threadID: expected.resumedThreadID,
                  workingDirectory: expected.workingDirectory, accountID: accountID,
              ) else { return nil }
        return .legacyLocal
    }

    /// The endpoint and optional authentication flags may sit between `--remote` and `resume`,
    /// but resume itself must name this exact thread immediately.
    static func matchesRemoteResume(_ arguments: [String], threadID: String) -> Bool {
        guard arguments.first.map({ URL(fileURLWithPath: $0).lastPathComponent }) == "codex",
              let resume = arguments.firstIndex(of: "resume"),
              resume + 1 < arguments.endIndex, arguments[resume + 1] == threadID
        else { return false }
        return arguments[..<resume].contains { $0 == "--remote" || $0.hasPrefix("--remote=") }
    }

    /// Older hosted CLIs have no managed `--remote` backend. Their launch included the exact
    /// account and directory; require both before reattaching an existing writer.
    static func matchesLegacyResume(
        _ arguments: [String], threadID: String, workingDirectory: String, accountID: String,
    ) -> Bool {
        guard arguments.first.map({ URL(fileURLWithPath: $0).lastPathComponent }) == "codex",
              !arguments.contains("--remote"),
              let resume = arguments.firstIndex(of: "resume"),
              resume + 1 < arguments.count, arguments[resume + 1] == threadID,
              let directory = arguments.firstIndex(of: "-C"), directory + 1 < arguments.count,
              URL(fileURLWithPath: arguments[directory + 1]).standardizedFileURL.path == workingDirectory
        else { return false }
        let accountKey = "mcp_servers.terminal_cockpit.env.TERMINAL_COCKPIT_ACCOUNT_ID="
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Terminal Cockpit/Accounts")
            .appendingPathComponent(accountID).appendingPathComponent("Logs").path
        return hasConfig(arguments, key: accountKey, value: accountID)
            || hasConfig(arguments, key: "log_dir=", value: logs)
    }

    private static func hasConfig(_ arguments: [String], key: String, value: String) -> Bool {
        arguments.indices.contains { index in
            arguments[index] == "-c" && index + 1 < arguments.count
                && arguments[index + 1].hasPrefix(key)
                && String(arguments[index + 1].dropFirst(key.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"")) == value
        }
    }

    public static func workingDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : nil
    }

    public static func arguments(of pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &bytes, &size, nil, 0) == 0 else { return nil }
        let count = bytes.withUnsafeBytes { $0.load(as: Int32.self) }
        guard count > 0 else { return nil }
        var cursor = MemoryLayout<Int32>.size
        while cursor < size, bytes[cursor] != 0 {
            cursor += 1
        }
        while cursor < size, bytes[cursor] == 0 {
            cursor += 1
        }
        var result: [String] = []
        while cursor < size, result.count < Int(count) {
            let end = bytes[cursor...].firstIndex(of: 0) ?? size
            guard end > cursor else { break }
            guard let argument = String(bytes: bytes[cursor ..< end], encoding: .utf8) else { return nil }
            result.append(argument)
            cursor = end + 1
        }
        return result.count == Int(count) ? result : nil
    }
}
