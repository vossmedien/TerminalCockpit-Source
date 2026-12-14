import CoreDomain
import Foundation

/// Machine-readable delivery proof of an installed app: which build and source commit it carries and,
/// on request, whether a given commit is contained in that revision. Read-only; no inbox, no app contact.
enum DeliveredRevisionCommand {
    static let name = "delivered-revision"
    static let defaultBundle = "/Applications/Terminal Cockpit.app"

    static let usage = """
    Usage:
      TerminalCockpitMemoryServer delivered-revision [--bundle <app>] [--contains <commit> --repo <git-dir>]
    Prints {"bundle","build","revision","contains"} (contains is null without --contains).
    With --contains: exit 0 contained · 1 not contained · 2 invalid or unknown revision/commit.
    Without it: exit 0 when the bundle is readable, 2 otherwise.
    """

    static func run(_ arguments: [String]) -> Int32 {
        guard let options = parsedOptions(arguments) else { return fail("Ungültige Option") }
        let bundle = options["bundle"] ?? defaultBundle
        guard let info = BundleDeliveryRevision.read(bundleURL: URL(fileURLWithPath: bundle)) else {
            return fail("Bundle nicht lesbar: \(bundle)")
        }
        var contains: Bool?
        var status: Int32 = 0
        if let commit = options["contains"] {
            guard let repo = options["repo"] else { return fail("--contains braucht --repo") }
            switch isAncestor(commit, of: info.revision, repo: repo) {
            case .some(true): contains = true
            case .some(false): contains = false; status = 1
            case .none: status = 2
            }
        } else if options["repo"] != nil {
            return fail("--repo braucht --contains")
        }
        printJSON(bundle: bundle, info: info, contains: contains)
        return status
    }

    /// nil when the revision is unknown or git cannot resolve either commit.
    static func isAncestor(_ commit: String, of revision: String?, repo: String) -> Bool? {
        guard let revision, isHash(commit), isHash(revision) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo, "merge-base", "--is-ancestor", commit, revision]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        switch process.terminationStatus {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    private static func isHash(_ value: String) -> Bool {
        (7 ... 64).contains(value.count) && value.allSatisfy(\.isHexDigit)
    }

    private static let valueOptions: Set = ["bundle", "contains", "repo"]

    private static func parsedOptions(_ arguments: [String]) -> [String: String]? {
        var options: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            guard arguments[index].hasPrefix("--") else { return nil }
            let key = String(arguments[index].dropFirst(2))
            guard valueOptions.contains(key), index + 1 < arguments.count, options[key] == nil else { return nil }
            options[key] = arguments[index + 1]
            index += 2
        }
        return options
    }

    private static func printJSON(bundle: String, info: BundleDeliveryRevision, contains: Bool?) {
        let object: [String: Any] = [
            "bundle": bundle,
            "build": info.build ?? NSNull(),
            "revision": info.revision ?? NSNull(),
            "contains": contains ?? NSNull(),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(message)\n\(usage)\n".utf8))
        return 2
    }
}
