import Foundation

/// A heavy build or test process on this Mac and the folder it runs in (TC#106). The shared host rule
/// keeps such work on Inhouse; on this Mac it is only the measured fallback of `inhouse-run`.
public struct HeavyBuildProcess: Equatable, Sendable {
    public let pid: Int32
    /// Short name of the work, e.g. "next build" or "xcodebuild".
    public let kind: String
    public let directory: String

    public init(pid: Int32, kind: String, directory: String) {
        self.pid = pid
        self.kind = kind
        self.directory = directory
    }
}

/// The pure rules: which command line is heavy, which ancestor makes it sanctioned, which session
/// folder owns it and whether it runs in a project copy inside that folder.
public enum HeavyBuildRules {
    /// Process names worth reading the command line of; everything else is skipped without a read.
    public static let candidateNames: Set = [
        "xcodebuild", "swift-build", "swift-test", "node", "bun", "docker", "java", "simctl",
    ]

    /// The kind of heavy work this command line starts, nil for anything else (asset builds included:
    /// vite, sass, tailwind and the like stay local by the user's rule of 13.11.2026).
    public static func kind(arguments: [String]) -> String? {
        guard let first = arguments.first else { return nil }
        let name = (first as NSString).lastPathComponent
        let rest = Array(arguments.dropFirst())
        switch name {
        case "xcodebuild":
            let queries: Set = ["-list", "-version", "-showsdks", "-showBuildSettings", "-help"]
            return rest.contains(where: queries.contains) ? nil : "xcodebuild"
        case "swift-build", "swift-test":
            return name.replacingOccurrences(of: "-", with: " ")
        case "node", "bun":
            return nextBuild(rest) ? "next build" : nil
        case "docker":
            return rest.contains("build") ? "docker build" : nil
        case "java":
            return rest.contains("org.gradle.wrapper.GradleWrapperMain") ? "gradle" : nil
        case "simctl":
            return rest.first == "boot" ? "simctl boot" : nil
        default:
            return nil
        }
    }

    /// `next build` as Node runs it: a `next` script or binary followed by `build`.
    private static func nextBuild(_ arguments: [String]) -> Bool {
        guard let index = arguments.firstIndex(where: {
            let last = ($0 as NSString).lastPathComponent
            return last == "next" || last == "next.js"
        }) else { return false }
        return arguments.indices.contains(index + 1) && arguments[index + 1] == "build"
    }

    /// Started through `inhouse-run` (its measured local fallback) or the guarded release script with its
    /// own capacity check: both are the sanctioned path and never reported.
    public static func isSanctioned(ancestorArguments: [[String]]) -> Bool {
        ancestorArguments.contains { arguments in
            arguments.prefix(3).contains {
                let name = ($0 as NSString).lastPathComponent
                return name == "inhouse-run" || name == "build-release.sh"
            }
        }
    }

    /// The owner whose folder holds `directory`, the deepest one when folders nest.
    public static func owner<ID>(of directory: String, among folders: [(id: ID, path: String)]) -> ID? {
        let target = standardized(directory)
        return folders
            .map { (id: $0.id, path: standardized($0.path)) }
            .filter { !$0.path.isEmpty && $0.path != "/" && (target == $0.path || target.hasPrefix($0.path + "/")) }
            .max { $0.path.count < $1.path.count }?.id
    }

    /// Tool folders that hold a manifest by design and are no copy of the project.
    static let toolFolders: Set = [
        ".build", ".next", ".git", ".swiftpm", ".cockpit", ".github", ".husky", ".vscode", ".idea",
        ".turbo", ".cache", ".expo", ".gradle", ".opencode", ".claude", ".codex", ".serena",
    ]

    /// A hidden top-level folder of `root` that holds its own project manifest, e.g. `.demo-run`: a copy
    /// of the project inside the worktree. `hasManifest` answers for a folder path (file reads stay out).
    public static func projectCopy(
        directory: String, root: String, hasManifest: (String) -> Bool,
    ) -> String? {
        let base = standardized(root), target = standardized(directory)
        guard target.hasPrefix(base + "/") else { return nil }
        let first = target.dropFirst(base.count + 1).split(separator: "/").first.map(String.init) ?? ""
        guard first.hasPrefix("."), !toolFolders.contains(first) else { return nil }
        return hasManifest(base + "/" + first) ? first : nil
    }

    /// Manifests that make a folder a project of its own.
    public static let manifests = ["package.json", "Package.swift", "pnpm-workspace.yaml", "project.yml"]

    static func standardized(_ path: String) -> String {
        let value = (path as NSString).standardizingPath
        return value.count > 1 && value.hasSuffix("/") ? String(value.dropLast()) : value
    }
}
