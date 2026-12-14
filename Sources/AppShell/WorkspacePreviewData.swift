import CoreDomain
import Foundation
import InstructionFeature

enum WorkspacePreviewData {
    private static let vsmProjectID = ProjectID(rawValue: stableUUID("10000000-0000-0000-0000-000000000001"))
    private static let milonkoProjectID = ProjectID(rawValue: stableUUID("10000000-0000-0000-0000-000000000002"))
    private static let displayPilotProjectID = ProjectID(rawValue: stableUUID("10000000-0000-0000-0000-000000000003"))
    private static let workAccountID = AccountID(rawValue: stableUUID("20000000-0000-0000-0000-000000000001"))
    private static let personalAccountID = AccountID(rawValue: stableUUID("20000000-0000-0000-0000-000000000002"))

    private static let baseSessions = [
        WorkspaceSession(
            id: SessionID(rawValue: stableUUID("30000000-0000-0000-0000-000000000001")),
            threadID: nil,
            projectID: vsmProjectID,
            accountID: workAccountID,
            project: "VSMBooking",
            session: "Waitlist E2E",
            account: "Work",
            model: "GPT-5.6 Sol",
            reasoning: "High",
            path: "~/Projects/VSMBooking",
            activity: .running,
            instructions: previewInstructions(path: "~/Projects/VSMBooking"),
            transcript: [
                .init(text: "$ codex resume waitlist-e2e", tone: .accent),
                .init(text: String(localized: "✓ Workspace geprüft", bundle: .main), tone: .success),
                .init(text: "› Implementiere Waitlist-Flow …", tone: .primary),
                .init(text: "  Tests: 128 bestanden", tone: .secondary),
            ],
        ),
        WorkspaceSession(
            id: SessionID(rawValue: stableUUID("30000000-0000-0000-0000-000000000002")),
            threadID: nil,
            projectID: milonkoProjectID,
            accountID: personalAccountID,
            project: "Milonko",
            session: "Import Runtime",
            account: "Personal",
            model: "GPT-5.6 Sol",
            reasoning: "Medium",
            path: "~/Projects/Milonko",
            activity: .ready,
            instructions: .empty,
            transcript: [
                .init(text: "$ codex resume import-runtime", tone: .accent),
                .init(text: String(localized: "✓ 256 Produkte live geprüft", bundle: .main), tone: .success),
                .init(text: String(localized: "› Bereit für die nächste Aufgabe", bundle: .main), tone: .primary),
            ],
        ),
        WorkspaceSession(
            id: SessionID(rawValue: stableUUID("30000000-0000-0000-0000-000000000003")),
            threadID: nil,
            projectID: displayPilotProjectID,
            accountID: workAccountID,
            project: "DisplayPilot",
            session: "Paste Automation",
            account: "Work",
            model: "GPT-5.6 Terra",
            reasoning: "High",
            path: "~/Projects/DisplayPilot",
            activity: .waiting,
            instructions: previewInstructions(path: "~/Projects/DisplayPilot"),
            transcript: [
                .init(text: "$ codex resume paste-automation", tone: .accent),
                .init(text: String(localized: "! Wartet auf Accessibility-Freigabe", bundle: .main), tone: .warning),
                .init(
                    text: String(localized: "  Keine Eingabe wird automatisch bestätigt.", bundle: .main),
                    tone: .secondary,
                ),
            ],
        ),
    ]

    static let sessions = makeSessions()

    private static func makeSessions() -> [WorkspaceSession] {
        let environment = ProcessInfo.processInfo.environment
        let requestedCount = Int(environment["TERMINAL_COCKPIT_FIXTURE_COUNT"] ?? "") ?? 3
        let count = min(12, max(3, requestedCount))
        return (0 ..< count).map { index in
            let template = baseSessions[index % baseSessions.count]
            if index == 0, let projectPath = environment["TERMINAL_COCKPIT_PROJECT_PATH"] {
                let projectURL = URL(fileURLWithPath: projectPath, isDirectory: true)
                return WorkspaceSession(
                    id: template.id,
                    threadID: template.threadID,
                    projectID: template.projectID,
                    accountID: template.accountID,
                    project: projectURL.lastPathComponent,
                    session: template.session,
                    account: template.account,
                    model: template.model,
                    reasoning: template.reasoning,
                    path: projectURL.path,
                    activity: template.activity,
                    instructions: template.instructions,
                    transcript: template.transcript,
                )
            }
            guard index >= baseSessions.count else { return template }
            return WorkspaceSession(
                id: SessionID(rawValue: stableUUID(String(format: "30000000-0000-0000-0000-%012d", index + 1))),
                threadID: template.threadID,
                projectID: template.projectID,
                accountID: template.accountID,
                project: template.project,
                session: "\(template.session) · \(index + 1)",
                account: template.account,
                model: template.model,
                reasoning: template.reasoning,
                path: template.path,
                activity: template.activity,
                instructions: template.instructions,
                transcript: template.transcript,
            )
        }
    }

    private static func stableUUID(_ value: String) -> UUID {
        UUID(uuidString: value) ?? UUID()
    }

    private static func previewInstructions(path: String) -> InstructionSnapshot {
        let sourcePath = path + "/AGENTS.md"
        let date = Date(timeIntervalSince1970: 1_753_200_000)
        let signature = InstructionFileSignature(size: 480, modifiedAt: date)
        return InstructionSnapshot(
            projectRoot: path,
            workingDirectory: path,
            globalRoot: nil,
            sources: [
                InstructionSource(
                    path: sourcePath,
                    displayPath: "AGENTS.md",
                    scope: .project,
                    state: .loaded,
                    signature: signature,
                ),
            ],
            verification: InstructionRuntimeVerification(
                loadedPaths: [sourcePath],
                signatures: [sourcePath: signature],
                verifiedAt: date,
            ),
            refreshedAt: date,
            watchedDirectories: [path],
        )
    }
}
