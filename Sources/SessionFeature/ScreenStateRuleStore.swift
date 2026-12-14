import Foundation

/// One validated local rule manifest, as shown in "Warum dieser Status?".
public struct ScreenStateRuleOverride: Equatable, Sendable {
    public let file: String
    public let agent: String
    public let ruleIDs: [String]

    public init(file: String, agent: String, ruleIDs: [String]) {
        self.file = file
        self.agent = agent
        self.ruleIDs = ruleIDs
    }
}

/// Loads the bundled screen rules plus optional, read-only local overrides. Overrides are a
/// fallback only: an agent's own report (app-server, hook, transcript) still outranks them.
///
/// The directory is checked at most every two seconds by the running app and on demand when the
/// status explanation opens. A malformed file is rejected as a whole; the bundled rules stay in
/// force and the reason is visible in "Warum dieser Status?".
@MainActor
public final class ScreenStateRuleStore {
    public static let shared = ScreenStateRuleStore()

    /// `~/Library/Application Support/Terminal Cockpit/Agent Detection`.
    public nonisolated static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Terminal Cockpit", isDirectory: true)
            .appendingPathComponent("Agent Detection", isDirectory: true)
    }

    public private(set) var rules: [ScreenStateRule]
    public private(set) var overrides: [ScreenStateRuleOverride]
    public private(set) var errors: [String]
    public private(set) var lastReloadAt: Date?

    private let directory: URL
    private var stamp: DirectoryStamp?
    private var lastCheck: Date

    private static let checkInterval: TimeInterval = 2

    public init(directory: URL = ScreenStateRuleStore.defaultDirectory) {
        self.directory = directory
        rules = ScreenStateRules.all
        overrides = []
        errors = []
        lastCheck = .distantPast
        reload()
    }

    public var overrideCount: Int {
        overrides.count
    }

    /// Lines for "Warum dieser Status?"; empty while every local file is valid.
    public var diagnosticLines: [String] {
        guard !errors.isEmpty else { return [] }
        var lines = [
            String(
                localized: "Statusregeln: \(errors.count) lokale Regeldatei(en) abgelehnt.",
                bundle: .main,
            ),
        ]
        lines += errors.prefix(2).map { error in
            String(localized: "Statusregeln: \(error)", bundle: .main)
        }
        return lines
    }

    /// Re-reads every JSON file, validates it as a whole, and merges it over the bundled rules:
    /// the same agent/id replaces a bundled rule, `enabled: false` removes it, a new id is added.
    public func reload() {
        var merged = ScreenStateRules.all
        var loaded: [ScreenStateRuleOverride] = []
        var problems: [String] = []
        guard FileManager.default.fileExists(atPath: directory.path) else {
            finishReload(rules: merged, overrides: [], errors: [])
            return
        }
        let files: [URL]
        do {
            files = try ruleFiles()
        } catch {
            problems.append(String(
                localized: "Verzeichnis nicht lesbar: \(error.localizedDescription)",
                bundle: .main,
            ))
            finishReload(rules: merged, overrides: [], errors: problems)
            return
        }
        for file in files {
            load(file, into: &merged, overrides: &loaded, problems: &problems)
        }
        finishReload(rules: merged, overrides: loaded, errors: problems)
    }

    /// Called once per polling cycle; a file change is picked up without restarting the app.
    public func refreshIfNeeded(now: Date = Date()) {
        guard now.timeIntervalSince(lastCheck) >= Self.checkInterval else { return }
        lastCheck = now
        guard currentStamp() != stamp else { return }
        reload()
    }

    public func classify(_ screen: String, agent: String? = nil) -> ScreenStateMatch {
        ScreenStateCatalog.classify(screen, agent: agent, rules: rules)
    }

    private func ruleFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles],
        )
        .filter {
            $0.pathExtension.lowercased() == "json"
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func load(
        _ file: URL,
        into merged: inout [ScreenStateRule],
        overrides: inout [ScreenStateRuleOverride],
        problems: inout [String],
    ) {
        do {
            let data = try Data(contentsOf: file)
            let parsed = try ScreenStateRuleValidation.parse(
                data: data, file: file.lastPathComponent,
            )
            for entry in parsed.entries {
                if let rule = entry.rule {
                    merge(rule, agent: parsed.agent, into: &merged)
                } else {
                    merged.removeAll { $0.agent == parsed.agent && $0.id == entry.id }
                }
            }
            overrides.append(ScreenStateRuleOverride(
                file: file.lastPathComponent,
                agent: parsed.agent,
                ruleIDs: parsed.entries.map(\.id),
            ))
        } catch {
            problems.append("\(file.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func merge(
        _ rule: ScreenStateRule, agent: String, into merged: inout [ScreenStateRule],
    ) {
        if let index = merged.firstIndex(where: { $0.agent == agent && $0.id == rule.id }) {
            merged[index] = rule
        } else {
            merged.append(rule)
        }
    }

    private func finishReload(
        rules: [ScreenStateRule], overrides: [ScreenStateRuleOverride], errors: [String],
    ) {
        self.rules = rules
        self.overrides = overrides
        self.errors = errors
        stamp = currentStamp()
        lastReloadAt = Date()
        lastCheck = Date()
    }

    private func currentStamp() -> DirectoryStamp? {
        let fileManager = FileManager.default
        guard let attributes = try? fileManager.attributesOfItem(atPath: directory.path) else {
            return nil
        }
        let directoryDate = attributes[.modificationDate] as? Date ?? .distantPast
        let files = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles],
        ))?
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        let fileStamps = files.map { file -> String in
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return "\(file.lastPathComponent):\(values?.fileSize ?? 0):"
                + "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
        return DirectoryStamp(directoryDate: directoryDate, files: fileStamps)
    }
}

private extension ScreenStateRuleStore {
    struct DirectoryStamp: Equatable {
        let directoryDate: Date
        let files: [String]
    }
}
