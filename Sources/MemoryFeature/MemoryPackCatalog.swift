import CoreDomain
import Foundation

public struct MemoryPackOption: Equatable, Sendable {
    public let configuration: MemoryPackConfiguration
    public let title: String
    public let detail: String
    public let available: Bool

    public init(
        configuration: MemoryPackConfiguration,
        title: String,
        detail: String,
        available: Bool,
    ) {
        self.configuration = configuration
        self.title = title
        self.detail = detail
        self.available = available
    }
}

public struct MemoryPackCatalog: Sendable {
    private let globalRoot: URL

    public init(
        globalRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".codex/memories", directoryHint: .isDirectory),
    ) {
        self.globalRoot = globalRoot
    }

    public func options(projectRoot: URL, accountID: AccountID) -> [MemoryPackOption] {
        let projectRoot = projectRoot
            .appending(path: ".codex/memories", directoryHint: .isDirectory)
        return [
            MemoryPackOption(
                configuration: .disabled,
                title: String(localized: "Kein zusätzliches Memory", bundle: .main),
                detail: String(localized: "Standard für neue Sessions", bundle: .main),
                available: true,
            ),
            option(
                scope: .global,
                root: globalRoot,
                ownerAccountID: accountID,
                title: String(localized: "Übergreifende Erinnerungen", bundle: .main),
            ),
            option(
                scope: .project,
                root: projectRoot,
                ownerAccountID: nil,
                title: String(localized: "Projekt-Erinnerungen", bundle: .main),
            ),
        ]
    }

    /// Explains availability without reading or copying the pack's contents.
    public func availabilityProblem(for root: URL) -> String? {
        let normalized = root.standardizedFileURL
        guard normalized.path == normalized.resolvingSymlinksInPath().path else {
            return String(localized: "Nicht verfügbar: Der freigegebene Ordnerpfad hat sich geändert.", bundle: .main)
        }
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        guard files.fileExists(atPath: normalized.path, isDirectory: &isDirectory) else {
            return String(localized: "Nicht verfügbar: Erinnerungsordner fehlt.", bundle: .main)
        }
        guard isDirectory.boolValue else {
            return String(localized: "Nicht verfügbar: Der Pfad ist kein Ordner.", bundle: .main)
        }
        guard files.isReadableFile(atPath: normalized.path) else {
            return String(localized: "Nicht verfügbar: Ordner ist nicht lesbar.", bundle: .main)
        }
        guard !hasIndex(in: normalized) else { return nil }
        let indexExists = ["memory_summary.md", "MEMORY.md"].contains {
            files.fileExists(atPath: normalized.appending(path: $0).path)
        }
        return indexExists
            ? String(localized: "Nicht verfügbar: Memory-Dateien sind nicht lesbar.", bundle: .main)
            : String(localized: "Nicht verfügbar: memory_summary.md oder MEMORY.md fehlt.", bundle: .main)
    }
}

private extension MemoryPackCatalog {
    func option(
        scope: MemoryPackScope,
        root: URL,
        ownerAccountID: AccountID?,
        title: String,
    ) -> MemoryPackOption {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let problem = availabilityProblem(for: canonicalRoot)
        return MemoryPackOption(
            configuration: MemoryPackConfiguration(
                scope: scope,
                approvedRootPath: canonicalRoot.path,
                ownerAccountID: ownerAccountID,
            ),
            title: title,
            detail: problem ?? approvedLocationDescription(for: scope),
            available: problem == nil,
        )
    }

    func approvedLocationDescription(for scope: MemoryPackScope) -> String {
        switch scope {
        case .disabled: String(localized: "Kein Ordner freigegeben.", bundle: .main)
        case .global: String(localized: "~/.codex/memories · nur lesend freigegeben", bundle: .main)
        case .project: String(localized: ".codex/memories im Projekt · nur lesend freigegeben", bundle: .main)
        }
    }

    func hasIndex(in root: URL) -> Bool {
        ["memory_summary.md", "MEMORY.md"].contains {
            let index = root.appending(path: $0)
            guard let properties = try? index.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  properties.isRegularFile == true, properties.isSymbolicLink != true else { return false }
            return FileManager.default.isReadableFile(atPath: index.path)
        }
    }
}
