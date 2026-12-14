import Foundation

/// Build caches every checkout of one project shares (TerminalCockpit #104), so a worktree costs its
/// sources and little else: one Xcode DerivedData location per project and scheme, pnpm's one content
/// store with hard-linked or cloned `node_modules`, and SwiftPM's shared dependency cache. A checkout's own
/// SwiftPM `.build` stays per checkout: a shared one would let `swift test --skip-build` in one worktree run
/// binaries another worktree built in between. `Scripts/shared-derived-data.zsh` derives the same path.
public enum SharedBuildCaches {
    /// Below the user's default DerivedData folder, beside Xcode's own shared module and compilation caches.
    public static func derivedDataRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: "Library/Developer/Xcode/DerivedData/Cockpit-Shared", directoryHint: .isDirectory)
    }

    /// `<root>/<project>/<scheme>`; the project is its main checkout's folder name, so all worktrees agree.
    public static func derivedData(project: String, scheme: String, root: URL = derivedDataRoot()) -> URL {
        root.appending(path: component(project), directoryHint: .isDirectory)
            .appending(path: component(scheme), directoryHint: .isDirectory)
    }

    /// The brief line: concrete paths for this project, the same rules for every provider and tool.
    public static func briefLine(project: String, root: URL = derivedDataRoot()) -> String {
        let derived = derivedData(project: project, scheme: "<Schema>", root: root).path
        return "Geteilte Build-Caches: Lokale Xcode-Builds nutzen -derivedDataPath \"\(derived)\" (ein Ort je "
            + "Projekt und Schema für alle Worktrees), pnpm seinen gemeinsamen Store (pnpm store path; "
            + "node_modules per Hardlink oder Clone, kein eigenes --store-dir), SwiftPM seinen gemeinsamen Cache "
            + "(~/Library/Caches/org.swift.swiftpm, kein eigenes --cache-path). Schwere Builds weiter nach "
            + "Lastregel über inhouse-run."
    }

    /// One path component: separators and control characters become "-", nothing walks upward.
    static func component(_ value: String) -> String {
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines).map { character -> Character in
            character == "/" || character == ":" || character.isNewline ? "-" : character
        }
        let text = String(cleaned)
        return text.isEmpty || text == "." || text == ".." ? "Projekt" : text
    }
}
