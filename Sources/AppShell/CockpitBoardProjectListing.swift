import Foundation
import GitHubBoardAdapter

/// TC#168: a project created in the Cockpit gets its repository into `board.json` by itself, whichever way
/// it was created. New is a project ID the ledger has not seen; without a readable ledger the projects of the
/// first loaded, non-empty list are its baseline (fail closed), so nothing registered before is ever added.
/// A repository that was listed and then taken off by hand is not added again. A ledger from before TC#389
/// tries its known projects once, so a project registered before TC#168 reaches the board too. A project without an
/// `origin`
/// stays pending and is asked again in the 60 s board slot. What may be listed decides `BoardRepositoryListing`.
actor CockpitBoardProjectListing {
    static let shared = CockpitBoardProjectListing()

    struct Project: Equatable, Sendable {
        var id: String
        var name: String
        var path: String
    }

    /// One small file beside `board.json`: project IDs, and every repository seen on the list.
    struct Ledger: Codable, Equatable {
        var known: Set<String>
        var pending: [String] = []
        var listed: Set<String> = []
        /// TC#389: nil in a ledger from before this field. Its projects were known but never decided, so
        /// the first pass of such a ledger tries them once; a baseline ledger starts as checked (fail closed).
        var existingChecked: Bool?
    }

    private let file: URL
    private let ledgerFile: URL
    private let origin: @Sendable (String) -> String?
    private var ledger: Ledger?

    init(
        file: URL = OpenCodeSessionSupport.applicationSupport.appending(path: "board.json"),
        origin: @escaping @Sendable (String) -> String? = CockpitBoardStart.originURL,
    ) {
        self.file = file
        ledgerFile = file.deletingLastPathComponent().appending(path: "board-projects.json")
        self.origin = origin
    }

    /// Takes the current projects: new ones become pending, then every pending one is tried. `projects` must
    /// be a completely loaded list; an empty one is no knowledge.
    func observe(_ projects: [Project]) {
        guard !projects.isEmpty else { return }
        var next = ledger ?? load(baseline: Set(projects.map(\.id)))
        next.pending += projects.map(\.id).filter { !next.known.contains($0) }
        next.known.formUnion(projects.map(\.id))
        if next.existingChecked != true {
            next.pending += projects.map(\.id).filter { !next.pending.contains($0) }
            next.existingChecked = true
        }
        // Every name ever on the list: one that is gone later was taken off by hand.
        next.listed.formUnion(BoardRepositoryListing.listed(in: file, isValid: Self.isValid))
        // Saved before the list is touched: a crash in between only tries the same project again.
        guard save(next) else { return }
        for project in projects where next.pending.contains(project.id) {
            guard let outcome = decide(project, formerlyListed: next.listed) else { continue }
            switch outcome {
            case .fileUnusable: continue
            case let .listed(repository), let .alreadyListed(repository): next.listed.insert(repository)
            case .refused: break
            }
            next.pending.removeAll { $0 == project.id }
            log(outcome, project)
        }
        save(next)
    }

    private static func isValid(_ data: Data) -> Bool {
        CockpitBoardComposition.configuration(from: data) != nil
    }

    /// Nil while the project has no `origin` yet.
    private func decide(_ project: Project, formerlyListed: Set<String>) -> BoardRepositoryListing.Outcome? {
        guard !BoardRepositoryListing.isCustomerFolder(project.path) else { return .refused(.customerFolder) }
        // An empty `url =` line reads as the bare key.
        guard let origin = origin(project.path), !origin.isEmpty, origin != "url" else { return nil }
        return BoardRepositoryListing.add(
            origin: origin, folder: project.path, projectName: project.name,
            defaultIntake: CockpitBoardIntake.defaultIntakeRepository, formerlyListed: formerlyListed, to: file,
            isValid: Self.isValid,
        )
    }

    /// One log entry per decision, with the project ID and the reason only (an `origin` can carry credentials).
    private func log(_ outcome: BoardRepositoryListing.Outcome, _ project: Project) {
        switch outcome {
        case .fileUnusable, .alreadyListed:
            break
        case .listed:
            CockpitOrchestrationLog.logger.notice("board.json: project \(project.id, privacy: .public) listed")
        case let .refused(reason):
            CockpitOrchestrationLog.logger.notice(
                "board.json: project \(project.id, privacy: .public) not listed: \(reason.rawValue, privacy: .public)",
            )
        }
    }

    /// A missing, unreadable or damaged ledger starts at the current projects and lists none of them.
    private func load(baseline current: Set<String>) -> Ledger {
        do {
            return try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: ledgerFile))
        } catch {
            CockpitOrchestrationLog.logger.notice(
                "board project ledger missing or unreadable; baseline of \(current.count, privacy: .public) projects",
            )
            return Ledger(known: current, existingChecked: true)
        }
    }

    /// False keeps the ledger as it was: a project is only tried once it is remembered.
    @discardableResult
    private func save(_ next: Ledger) -> Bool {
        guard next != ledger else { return true }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(next).write(to: ledgerFile, options: .atomic)
        } catch {
            CockpitOrchestrationLog.logger.error("board project ledger not saved")
            return false
        }
        ledger = next
        return true
    }
}

extension CockpitBoardProjectListing {
    /// Observes the loaded projects. An incomplete list would make old projects look new later, and an instance
    /// on its own data folder (measurement launch) has other projects than this `board.json`.
    @MainActor
    static func take(
        _ controller: CockpitProjectController, into listing: CockpitBoardProjectListing = .shared,
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) async {
        guard controller.didLoadProjects, OpenCodeRestartInterrupt.ownsAccountHomes(environment: environment)
        else { return }
        await listing.observe(controller.listedProjects.map {
            .init(id: $0.id.rawValue.uuidString, name: $0.name, path: $0.canonicalPath)
        })
    }
}
