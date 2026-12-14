import Foundation
import Synchronization

extension CockpitBoardIntakeRun {
    static func folder(
        for repository: String? = nil, aliases: [String] = [], intakeRepository: String, folders: [String],
        remote: (String) -> String? = CockpitBoardStart.originURL,
    ) -> String? {
        if let repository, repository.lowercased() != intakeRepository.lowercased() {
            let folder = CockpitBoardStart.folder(for: repository, aliases: aliases, in: folders, remote: remote)
            noteFolder(folder != nil, of: repository)
            return folder
        }
        let owner = intakeRepository.split(separator: "/").first.map(String.init) ?? ""
        return CockpitBoardStart.folder(for: intakeRepository, aliases: aliases, in: folders, remote: remote)
            ?? CockpitBoardStart.folder(for: "\(owner)/TerminalCockpit", in: folders, remote: remote)
    }

    /// How long a repository without a folder waits before a pass looks for it again.
    static let missingFolderRetry: TimeInterval = 10 * 60
    /// Repository (lowercased) → when its folder was last missing; wall clock of this process, so a restart
    /// looks again at once.
    private static let missingFolders = Mutex<[String: Date]>([:])

    private static func noteFolder(_ found: Bool, of repository: String) {
        let key = repository.lowercased()
        let now = Date()
        let fresh = missingFolders.withLock { missing -> Bool in
            guard !found else {
                missing[key] = nil
                return false
            }
            let marked = missing[key].map { now.timeIntervalSince($0) < missingFolderRetry } ?? false
            missing[key] = now
            return !marked
        }
        if fresh {
            CockpitOrchestrationLog.logger.error(
                "board intake: kein Ordner für \(repository, privacy: .public); wartet auf Registrierung",
            )
        }
    }

    static func waitingForFolder() -> Set<String> {
        let now = Date()
        return missingFolders.withLock { missing in
            Set(missing.filter { now.timeIntervalSince($0.value) < missingFolderRetry }.keys)
        }
    }
}
