import CoreDomain
import Foundation
import PersistenceAPI

enum M81FixtureFactory {
    static let accountID = AccountID(
        rawValue: UUID(uuidString: "62000000-0000-0000-0000-000000000001") ?? UUID(),
    )
    static let timestamp = Date(timeIntervalSince1970: 1_721_700_000)

    static let accountProfile = PersistedAccountProfile(
        id: accountID,
        alias: "Performance-Testprofil",
        createdAt: timestamp,
        updatedAt: timestamp,
    )

    static func supportURL() throws -> URL {
        let path = ProcessInfo.processInfo.environment["TERMINAL_COCKPIT_APP_SUPPORT_PATH"]
            ?? "/tmp/terminal-cockpit-m81-fixture"
        let url = URL(filePath: path, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func workspace(supportURL: URL) throws -> PersistedWorkspace {
        let projects = try (0 ..< 50).map { index in
            let root = supportURL.appending(
                path: String(format: "Project-%02d", index + 1),
                directoryHint: .isDirectory,
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return PersistedProject(
                id: ProjectID(rawValue: identifier(kind: 1, index: index)),
                name: String(format: "Performance-Projekt %02d", index + 1),
                canonicalPath: root.path,
                groupName: index < 25 ? "Aktiv" : "Archiv",
                sortOrder: index,
                lastOpenedAt: timestamp.addingTimeInterval(TimeInterval(-index * 60)),
            )
        }
        let sessions = projects.enumerated().flatMap { projectIndex, project in
            (0 ..< 2).map { slot in
                let sessionIndex = projectIndex * 2 + slot
                return PersistedSessionReference(
                    id: SessionID(rawValue: identifier(kind: 2, index: sessionIndex)),
                    projectID: project.id,
                    accountID: accountID,
                    threadID: identifier(kind: 3, index: sessionIndex).uuidString.lowercased(),
                    name: "Session \(slot + 1) · Projekt \(projectIndex + 1)",
                    model: sessionIndex.isMultiple(of: 2) ? "gpt-5.6" : "gpt-5.6-mini",
                    reasoning: sessionIndex.isMultiple(of: 3) ? "high" : "medium",
                    updatedAt: timestamp.addingTimeInterval(TimeInterval(-sessionIndex)),
                )
            }
        }
        return PersistedWorkspace(projects: projects, sessions: sessions)
    }

    private static func identifier(kind: Int, index: Int) -> UUID {
        let value = String(
            format: "81000000-0000-4000-8%03x-%012llx",
            kind,
            UInt64(index + 1),
        )
        return UUID(uuidString: value) ?? UUID()
    }
}
