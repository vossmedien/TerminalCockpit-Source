import CoreDomain
import Foundation

/// Where a lead's delegated worker works (user decision 16.11.2026, TerminalCockpit #104): a follow-up
/// takes over its predecessor's worktree and branch, a small task with provably separate files works in
/// the main checkout (on the default branch, level with origin) with path-limited commits while no other
/// writer of the project runs (#176: in its own worktree or in the main checkout, the lead not counted),
/// everything else gets a new worktree. Pure: the caller
/// gathers the facts; every decision carries the reason the brief and the log show.
public enum WorkerPlacement {
    public enum Place: Equatable, Sendable {
        case predecessorWorktree(directory: String, branch: String, predecessor: String)
        case mainCheckout(directory: String, branch: String)
        case newWorktree
    }

    public struct Decision: Equatable, Sendable {
        public let place: Place
        public let reason: String
    }

    /// The predecessor's worktree as the Cockpit and Git see it right now.
    public struct Predecessor: Equatable, Sendable {
        public var delegationID: String
        /// Nil when the predecessor worked without a worktree of its own.
        public var directory: String?
        public var branch: String?
        public var reported: Bool
        public var exists: Bool
        /// The worktree's HEAD is the predecessor's branch.
        public var onBranch: Bool
        /// A Cockpit session other than the predecessor's works or rests there.
        public var otherSessions: Int
        /// A live session (also the predecessor's) or an OS process has its working directory there.
        public var heldBy: String?
        /// The Cockpit knows a worker with this delegation in the project.
        public var known: Bool
        /// Unsaved changes there that another worker than the predecessor may have left.
        public var foreignChanges: Bool

        public init(
            delegationID: String, directory: String?, branch: String?, reported: Bool, exists: Bool = false,
            onBranch: Bool = false, otherSessions: Int = 0, heldBy: String? = nil, known: Bool = true,
            foreignChanges: Bool = false,
        ) {
            self.delegationID = delegationID
            self.directory = directory
            self.branch = branch
            self.reported = reported
            self.exists = exists
            self.onBranch = onBranch
            self.otherSessions = otherSessions
            self.heldBy = heldBy
            self.known = known
            self.foreignChanges = foreignChanges
        }
    }

    /// The project's main checkout: its branch and the files someone changed there without committing.
    public struct MainCheckout: Equatable, Sendable {
        public var directory: String
        /// Nil on a detached HEAD or when Git could not be read.
        public var branch: String?
        public var uncommitted: [String]
        public var defaultBranch: String?
        /// HEAD equals `origin/<default>` (or there is no such remote-tracking branch).
        public var levelWithOrigin: Bool

        public init(
            directory: String, branch: String?, uncommitted: [String], defaultBranch: String?, levelWithOrigin: Bool,
        ) {
            self.directory = directory
            self.branch = branch
            self.uncommitted = uncommitted
            self.defaultBranch = defaultBranch
            self.levelWithOrigin = levelWithOrigin
        }
    }

    public static func decide(
        taskClass: DelegationTaskClass?, ownedFiles: [String], predecessor: Predecessor?,
        mainCheckout: MainCheckout?, parallelWriters: Int, isOwnedPath: (String) -> Bool,
    ) -> Decision {
        var reasons: [String] = []
        if let predecessor {
            switch takeover(predecessor) {
            case let .success(place):
                return .init(place: place, reason: "Folgeauftrag zu \(predecessor.delegationID): \(takenOver)")
            case let .failure(refusal):
                reasons.append(
                    "Folgeauftrag zu \(predecessor.delegationID), Worktree nicht übernommen: \(refusal.text)",
                )
            }
        }
        switch mainCheckoutPlace(
            taskClass: taskClass, ownedFiles: ownedFiles, mainCheckout: mainCheckout,
            parallelWriters: parallelWriters, isOwnedPath: isOwnedPath,
        ) {
        case let .success(place):
            reasons.append("Kleine Aufgabe (\(taskClass?.rawValue ?? "?")) mit nachweislich getrennten Dateien: "
                + "Haupt-Checkout mit pfadbegrenzten Commits.")
            return .init(place: place, reason: reasons.joined(separator: " "))
        case let .failure(refusal):
            reasons.append("Eigener Worktree: \(refusal.text)")
            return .init(place: .newWorktree, reason: reasons.joined(separator: " "))
        }
    }

    static let takenOver = "Worktree und Branch des Vorgängers übernommen (sauber/nur Vorgänger, kein Prozess)."

    struct Refusal: Error, Equatable {
        let text: String
    }

    static func takeover(_ predecessor: Predecessor) -> Result<Place, Refusal> {
        guard predecessor.known else { return .failure(.init(text: "Vorgänger in diesem Projekt unbekannt")) }
        guard let directory = predecessor.directory, let branch = predecessor.branch else {
            return .failure(.init(text: "der Vorgänger hatte keinen eigenen Worktree"))
        }
        guard branch.hasPrefix("cockpit/") else { return .failure(.init(text: "kein Cockpit-Branch")) }
        guard predecessor.reported else { return .failure(.init(text: "der Vorgänger hat noch nicht berichtet")) }
        guard predecessor.exists else { return .failure(.init(text: "der Worktree ist nicht mehr da")) }
        guard predecessor.onBranch else { return .failure(.init(text: "HEAD steht nicht auf dem Vorgänger-Branch")) }
        guard predecessor.otherSessions == 0 else {
            return .failure(.init(text: "eine andere Session arbeitet in diesem Worktree"))
        }
        guard !predecessor.foreignChanges else {
            return .failure(.init(text: "ungesicherte Änderungen, die auch ein anderer Worker hinterlassen haben kann"))
        }
        if let holder = predecessor.heldBy {
            return .failure(.init(text: "noch gehalten von \(holder)"))
        }
        return .success(.predecessorWorktree(
            directory: directory, branch: branch, predecessor: predecessor.delegationID,
        ))
    }

    static func mainCheckoutPlace(
        taskClass: DelegationTaskClass?, ownedFiles: [String], mainCheckout: MainCheckout?,
        parallelWriters: Int, isOwnedPath: (String) -> Bool,
    ) -> Result<Place, Refusal> {
        guard let taskClass, taskClass != .demanding else {
            return .failure(.init(text: "Aufgabenklasse \(taskClass?.rawValue ?? "unbekannt") ist nicht klein"))
        }
        // Two workers in one checkout share its index and HEAD (#176/#194); a count, never their names.
        guard parallelWriters <= 0 else {
            return .failure(.init(text: "\(parallelWriters) weitere Worker laufen parallel im Projekt"))
        }
        guard !ownedFiles.isEmpty, ownedFiles.allSatisfy({ concretePath($0) && isOwnedPath($0) }) else {
            return .failure(.init(text: "eigene Dateien sind keine nachweisbaren Pfade im Projekt"))
        }
        guard let mainCheckout, let branch = mainCheckout.branch else {
            return .failure(.init(text: "Haupt-Checkout nicht lesbar oder ohne Branch"))
        }
        // A checkout on another or stale branch would hand the worker old code and a foreign branch (lead, #104).
        guard branch == mainCheckout.defaultBranch else {
            return .failure(.init(text: "Haupt-Checkout steht nicht auf dem Standardzweig"))
        }
        guard mainCheckout.levelWithOrigin else {
            return .failure(.init(text: "Haupt-Checkout ist nicht gleichauf mit origin"))
        }
        let shared = DelegationContract.overlapping(ownedFiles, mainCheckout.uncommitted)
        guard shared.isEmpty else {
            // A count, not the paths: the reason also goes to the log, which holds no project content.
            return .failure(.init(
                text: "uncommittete Änderungen im Haupt-Checkout berühren \(shared.count) eigene Pfade",
            ))
        }
        return .success(.mainCheckout(directory: mainCheckout.directory, branch: branch))
    }

    /// A relative path without placeholder, parent step, or the whole project; a description is none.
    static func concretePath(_ value: String) -> Bool {
        let path = value.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !path.isEmpty, path != ".", !value.hasPrefix("/"), !value.hasPrefix("~") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains("..") && !components.contains("")
            && path.rangeOfCharacter(from: CharacterSet(charactersIn: "*?[]{}(),;\n")) == nil
    }

    /// The owned files that are an existing file or folder of the project, or a new file whose folder exists;
    /// never outside it. Reads the file system, so callers on the main actor run it detached.
    public static func projectPaths(_ files: [String], root: URL) -> Set<String> {
        let root = root.standardizedFileURL
        return Set(files.filter { path in
            let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let target = root.appending(path: trimmed).standardizedFileURL
            guard target.path.hasPrefix(root.path + "/") else { return false }
            if FileManager.default.fileExists(atPath: target.path) {
                return true
            }
            var isDirectory: ObjCBool = false
            return trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
                && FileManager.default.fileExists(
                    atPath: target.deletingLastPathComponent().path,
                    isDirectory: &isDirectory,
                ) && isDirectory.boolValue
        })
    }
}
