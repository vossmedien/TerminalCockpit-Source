import Foundation

/// Capabilities a delegated task asks of the host that runs it (TC#205). A remote site only takes
/// work whose requirements it actually provides (e.g. a pushable Git remote or local build tools).
public struct RemoteTaskRequirements: Equatable, Sendable {
    /// Acceptance criteria or instructions ask the worker to push commits or open a PR via `gh`.
    public var requiresPush: Bool
    /// Acceptance criteria or check budget ask for builds, tests or verification gates (`inhouse-run`, `build-run`, …).
    public var requiresBuildTools: Bool
    /// Task or project requires Apple/Swift/Xcode tools (`xcodebuild`, `swift build/test`, `.xcodeproj`,
    /// `Package.swift`, …).
    public var requiresAppleBuild: Bool

    public static let none = Self(requiresPush: false, requiresBuildTools: false, requiresAppleBuild: false)

    public init(
        requiresPush: Bool = false, requiresBuildTools: Bool = false, requiresAppleBuild: Bool = false,
    ) {
        self.requiresPush = requiresPush
        self.requiresBuildTools = requiresBuildTools
        self.requiresAppleBuild = requiresAppleBuild
    }

    public static func infer(
        acceptanceCriteria: [String] = [],
        checkBudget: String? = nil,
        task: String? = nil,
        workingDirectory: URL? = nil,
    ) -> Self {
        let lines = acceptanceCriteria + [checkBudget, task].compactMap(\.self)
        let push = lines.contains(where: lineRequiresPush)
        let apple = lines.contains(where: lineRequiresAppleBuild)
            || workingDirectory.map(isAppleProject(in:)) == true
        let build = apple || lines.contains(where: lineRequiresBuildTools)
        return Self(requiresPush: push, requiresBuildTools: build, requiresAppleBuild: apple)
    }

    /// True when `directory` (or its enclosing repository root) is an Apple/Swift/Xcode project or carries
    /// Swift/Xcode gate scripts (`#266`).
    public static func isAppleProject(in directory: URL) -> Bool {
        let fm = FileManager.default
        var current = directory.standardizedFileURL
        for _ in 0 ..< 4 {
            let markers = ["Package.swift", "project.yml", "Scripts/affected-tests.sh", "Scripts/quality.sh"]
            if markers.contains(where: { fm.fileExists(atPath: current.appending(path: $0).path) }) {
                return true
            }
            if let items = try? fm.contentsOfDirectory(atPath: current.path),
               items.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) {
                return true
            }
            if fm.fileExists(atPath: current.appending(path: ".git").path) {
                break
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return false
    }

    private static let pushNegations = [
        "kein push", "keinen push", "nicht pushen", "nicht gepusht", "ohne push",
        "no push", "do not push", "don't push", "never push", "kein git push",
    ]

    private static let pushPatterns = [
        #"\bgit\s+push\b"#,
        #"\bpushen\b"#,
        #"\bgepusht\b"#,
        #"\bpush\s+(auf|nach|zu|to|into|origin|branch)\b"#,
        #"\bgh\s+pr\b"#,
        #"\bremote\s+origin\b"#,
        #"\bpush\b"#,
    ]

    private static let appleBuildPatterns = [
        #"\bxcodebuild\b"#,
        #"\bxcrun\b"#,
        #"\bsimctl\b"#,
        #"\bswift\s+(test|build|package|run)\b"#,
        #"\b(--class\s+apple|class\s+apple)\b"#,
        #"\baffected-tests\.sh\b"#,
        #"\brelease-quick-gates\.sh\b"#,
        #"\bquality\.sh\b"#,
        #"\bbuild-release\.sh\b"#,
        #"\bui-run\.sh\b"#,
        #"\bpackage\.swift\b"#,
        #"\.xcodeproj\b"#,
        #"\.xcworkspace\b"#,
    ]

    private static let buildPatterns = appleBuildPatterns + [
        #"\binhouse-run\b"#,
        #"\bbuild-run\b"#,
        #"\brelease-quick-gates\b"#,
        #"\b(npm|pnpm|yarn)\s+(test|run|build)\b"#,
        #"\b(pytest|jest|vitest|cargo\s+test|go\s+test)\b"#,
        #"\b(prüflauf|prüfläufe|prueflauf|prueflaeufe|testlauf|testläufe)\b"#,
        #"\bgates?\s+(grün|gruen|pass|bestanden)\b"#,
    ]

    private static func lineRequiresPush(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if pushNegations.contains(where: { lower.contains($0) }) {
            return false
        }
        return pushPatterns.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }

    private static func lineRequiresBuildTools(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return buildPatterns.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }

    private static func lineRequiresAppleBuild(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return appleBuildPatterns.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }
}
