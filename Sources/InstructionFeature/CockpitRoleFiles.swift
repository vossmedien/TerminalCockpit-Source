import Foundation
import os
import Synchronization

/// A Cockpit role and its editable Markdown file (user decision 18.10.2026, analogous to OpenClaw's
/// `SOUL.md`): the global file in the organisation folder, then an optional `.cockpit/<ROLE>.md` of the
/// project. A changed file takes effect at the next start or resume, without a build.
public enum CockpitRole: String, CaseIterable, Sendable {
    case lead = "LEAD"
    case orchestrator = "ORCHESTRATOR"
    case worker = "WORKER"

    public var fileName: String {
        rawValue + ".md"
    }
}

/// Reads role files with synchronous file I/O: call it off the main actor (`load` detaches).
public struct CockpitRoleFiles: Sendable {
    public static let standardDirectory = URL(
        fileURLWithPath: "~/Projects/_Organisation/Codex/roles",
        isDirectory: true,
    )
    /// Global role text (file or code fallback); a longer text is cut, marked and the cut logged and
    /// reported. It holds the lead's own file: 8192 cut its 9997-byte text in the middle of a sentence
    /// for three days (TC#100).
    public static let maximumBytes = 12288
    /// The project's `.cockpit/<ROLE>.md` has its own budget, so a long global file cannot
    /// silently push it out; a longer addition is cut and marked the same way.
    public static let maximumProjectBytes = 4096

    /// A part of a role text that did not fit its own limit: the role, the part, its real size and the
    /// limit. The text goes in cut at a character boundary and marked; the caller tells the user that
    /// this part is missing.
    public struct Cut: Equatable, Sendable {
        /// The two parts of a role text, each with its own budget and marker.
        public enum Part: String, Sendable {
            case global
            case projectAddition
        }

        public let role: CockpitRole
        public let part: Part
        public let actualBytes: Int
        public let limit: Int
        /// True when the cut text is the role's code fallback, not its file: the banner must not name a
        /// file that is not that size.
        public let isFallback: Bool

        public init(
            role: CockpitRole, part: Part = .global, actualBytes: Int, limit: Int, isFallback: Bool = false,
        ) {
            self.role = role
            self.part = part
            self.actualBytes = actualBytes
            self.limit = limit
            self.isFallback = isFallback
        }

        /// What the log, the marker in the text and the banner call the cut part: the role's own file
        /// (or its code fallback) or the project's addition. Naming the part keeps a big addition from
        /// blaming a file that is not that size (TC#100).
        public var label: String {
            switch part {
            case .global: "Rollentext \(role.rawValue)"
            case .projectAddition: "Projektzusatz .cockpit/\(role.fileName)"
            }
        }
    }

    public struct Text: Equatable, Sendable {
        public let text: String
        /// False when the global file was missing or unreadable and the code text stood in.
        public let fromFile: Bool
        /// Set when a part was longer than its limit and only its beginning reached the session: the
        /// role's own text before its project addition. Both cut parts are named in the text itself.
        public let cut: Cut?

        public init(text: String, fromFile: Bool, cut: Cut? = nil) {
            self.text = text
            self.fromFile = fromFile
            self.cut = cut
        }
    }

    public let directory: URL
    public let maximumBytes: Int
    public let maximumProjectBytes: Int
    private let log: @Sendable (String) -> Void

    public init(
        directory: URL = standardDirectory, maximumBytes: Int = maximumBytes,
        maximumProjectBytes: Int = maximumProjectBytes,
        log: @escaping @Sendable (String) -> Void = CockpitRoleFiles.logOnce,
    ) {
        self.directory = directory
        self.maximumBytes = maximumBytes
        self.maximumProjectBytes = maximumProjectBytes
        self.log = log
    }

    /// The role text off the main actor.
    public func load(_ role: CockpitRole, projectDirectory: URL?, fallback: String?) async -> Text? {
        await Task.detached(priority: .userInitiated) {
            text(for: role, projectDirectory: projectDirectory, fallback: fallback)
        }.value
    }

    /// Global file (else `fallback`), then the project's addition; nil only without any text.
    public func text(for role: CockpitRole, projectDirectory: URL?, fallback: String?) -> Text? {
        let globalURL = directory.appending(path: role.fileName)
        let global = read(globalURL)
        if global == nil {
            log("Rollendatei fehlt oder ist unlesbar, Code-Text gilt: \(globalURL.path)")
        }
        let project = projectDirectory.flatMap {
            read($0.appending(path: ".cockpit", directoryHint: .isDirectory).appending(path: role.fileName))
        }
        let base = (global ?? fallback?.trimmingCharacters(in: .whitespacesAndNewlines))
            .map { capped($0, limit: maximumBytes, role: role, part: .global, isFallback: global == nil) }
        let addition = project.map {
            capped($0, limit: maximumProjectBytes, role: role, part: .projectAddition, isFallback: false)
        }
        let parts = [base?.text, addition?.text].compactMap(\.self).filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return Text(
            text: parts.joined(separator: "\n\n"), fromFile: global != nil,
            cut: base?.cut ?? addition?.cut,
        )
    }

    private func read(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Cuts at a character boundary so the text stays valid UTF-8, says so in the text (the agent
    /// reading it must know that rules are missing) and hands the cut back for the banner.
    private func capped(
        _ text: String, limit: Int, role: CockpitRole, part: Cut.Part, isFallback: Bool,
    ) -> (text: String, cut: Cut?) {
        guard text.utf8.count > limit else { return (text, nil) }
        let cut = Cut(role: role, part: part, actualBytes: text.utf8.count, limit: limit, isFallback: isFallback)
        log("\(cut.label) über \(limit) Bytes (\(text.utf8.count)), gekürzt")
        var result = ""
        var bytes = 0
        for character in text {
            bytes += character.utf8.count
            guard bytes <= limit else { break }
            result.append(character)
        }
        return (
            result + "\n\n[\(cut.label) gekürzt: Grenze von \(limit) Bytes UTF-8 erreicht, der Rest fehlt.]",
            cut,
        )
    }
}

public extension CockpitRoleFiles {
    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "roles")
    private static let logged = Mutex(Set<String>())

    /// Each distinct message once per app run; every start re-reads the files and would repeat it.
    static let logOnce: @Sendable (String) -> Void = { message in
        guard logged.withLock({ $0.insert(message).inserted }) else { return }
        logger.notice("\(message, privacy: .public)")
    }
}
