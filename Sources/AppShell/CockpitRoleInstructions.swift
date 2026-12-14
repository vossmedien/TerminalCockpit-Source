import ClaudeCLIAdapter
import CoreDomain
import Foundation
import InstructionFeature
import Synchronization

/// D2b: a session's role comes from its editable role file, read at every start and resume; the code
/// texts below stand in when the file is missing or unreadable.
enum CockpitRoleInstructions {
    /// Cuts the user was told about this run: the files are read at every start and resume, the
    /// banner belongs to the situation, not to each launch (same rule as the log's `logOnce`).
    private static let announced = Mutex(Set<String>())

    static func role(isProjectLead: Bool, isWorker: Bool) -> CockpitRole? {
        isProjectLead ? .lead : isWorker ? .worker : nil
    }

    /// The lead's role prose before its file; the reply convention and the lockdown are added separately.
    static let leadFallback = CockpitProjectLeadLaunchPayload.goalFreeRule + " "
        + CockpitProjectLeadLaunchPayload.roleInstruction + " " + CockpitProjectLeadLaunchPayload.subagentRule

    /// A Claude tile's role text with its code fallback; nil for the user's own tiles.
    static func claudeText(
        isProjectLead: Bool, isWorker: Bool, directory: URL, files: CockpitRoleFiles = .init(),
    ) async -> CockpitRoleFiles.Text? {
        guard let role = role(isProjectLead: isProjectLead, isWorker: isWorker) else { return nil }
        return await loaded(
            role, directory: directory, fallback: role == .lead ? leadFallback : ClaudeWorkerRules.profile,
            files: files,
        )
    }

    /// Codex leads and workers and the orchestrator: only files (global and project). Without them nothing is
    /// added, since their code texts already reach them in the first request, the worker brief or the prompt.
    static func text(
        for role: CockpitRole, directory: URL?, files: CockpitRoleFiles = .init(),
    ) async -> String? {
        await loaded(role, directory: directory, fallback: nil, files: files)?.text
    }

    /// An OpenCode lead's or worker's role, read like Codex's from the files alone. It replaces the
    /// account's global `AGENTS.md` only when the global role file was read: that file is written as the
    /// replacement of the global working rules (as for a Claude worker), and the global `AGENTS.md`
    /// (`~/.codex/AGENTS.md`, about 50 KB) would otherwise stand twice beside it in a free model's
    /// context. A project addition alone adds to the global rules. Unlike Codex, OpenCode has a safe
    /// switch per session: the tile's own config directory (`OpenCodeAccountProvisioning`).
    static func openCodeRole(
        isProjectLead: Bool, isWorker: Bool, directory: URL, files: CockpitRoleFiles = .init(),
    ) async -> (text: String, replacesGlobalRules: Bool)? {
        guard let role = role(isProjectLead: isProjectLead, isWorker: isWorker),
              let text = await loaded(role, directory: directory, fallback: nil, files: files) else { return nil }
        return (text.text, text.fromFile)
    }

    /// The role text; a text over the limit reaches the session cut and is reported here (TC#100).
    private static func loaded(
        _ role: CockpitRole, directory: URL?, fallback: String?, files: CockpitRoleFiles,
    ) async -> CockpitRoleFiles.Text? {
        let text = await files.load(role, projectDirectory: directory, fallback: fallback)
        if let cut = text?.cut {
            await announce(cut)
        }
        return text
    }

    /// The banner for a cut role text: the log's line stays, and the user learns of the missing part
    /// instead of running silently with half a role. One banner per cut per run, no session to link.
    @MainActor
    private static func announce(_ cut: CockpitRoleFiles.Cut) {
        guard announced.withLock({ $0.insert(cutKey(cut)).inserted }) else { return }
        CockpitSessionNotices.post(notice(cut), sessionID: nil, topic: "role-text-cut")
    }

    /// Role, cut part, real size and limit, the way the banner and the log name them. The part is named
    /// because the file and its project addition have budgets of their own (TC#100).
    static func notice(_ cut: CockpitRoleFiles.Cut) -> CockpitSessionNotices.Part {
        CockpitSessionNotices.Part(
            kind: .roleTextCut,
            title: String(localized: "Rollentext gekürzt: \(cut.role.rawValue)", bundle: .main),
            body: body(cut),
        )
    }

    /// Names the exact file that was cut: the role's own file or the project's addition, never the
    /// other one with a size it does not have.
    /// Names the exact text that was cut: the role's file, its code fallback or the project's addition,
    /// never another one with a size it does not have.
    private static func body(_ cut: CockpitRoleFiles.Cut) -> String {
        switch cut.part {
        case .global where cut.isFallback:
            String(
                localized: """
                Der Code-Rollentext für \(cut.role.rawValue) hat \(cut.actualBytes) Bytes, die Grenze liegt bei \
                \(cut.limit) Bytes. Der Text wurde an einer Zeichengrenze gekürzt und fehlt ab dort in der Session.
                """,
                bundle: .main,
            )
        case .global:
            String(
                localized: """
                Die Rollendatei \(cut.role.fileName) hat \(cut.actualBytes) Bytes, die Grenze liegt bei \
                \(cut.limit) Bytes. Der Text wurde an einer Zeichengrenze gekürzt und fehlt ab dort in der Session.
                """,
                bundle: .main,
            )
        case .projectAddition:
            String(
                localized: """
                Der Projektzusatz .cockpit/\(cut.role.fileName) hat \(cut.actualBytes) Bytes, die Grenze liegt \
                bei \(cut.limit) Bytes. Der Text wurde an einer Zeichengrenze gekürzt und fehlt ab dort in der \
                Session.
                """,
                bundle: .main,
            )
        }
    }

    private static func cutKey(_ cut: CockpitRoleFiles.Cut) -> String {
        "\(cut.role.rawValue)|\(cut.part.rawValue)|\(cut.actualBytes)|\(cut.limit)|\(cut.isFallback)"
    }

    /// Whether a Claude tile drops the user's global file: a worker whenever it has its profile (D2), a lead
    /// only with its role file, because the lead's code text holds no general working rules.
    static func excludesGlobalRules(_ text: CockpitRoleFiles.Text?, isProjectLead: Bool, isWorker: Bool) -> Bool {
        guard let text else { return false }
        return isProjectLead ? text.fromFile : isWorker
    }

    /// After the session's settings are final; the role text itself is already in the request.
    static func excludeGlobalRules(
        _ text: CockpitRoleFiles.Text?, isProjectLead: Bool, isWorker: Bool,
        to request: inout ClaudeSessionLaunchRequest, configurationDirectory: URL?,
    ) {
        guard excludesGlobalRules(text, isProjectLead: isProjectLead, isWorker: isWorker) else { return }
        ClaudeWorkerRules.excludeUserInstructions(from: &request, configurationDirectory: configurationDirectory)
    }
}

extension CockpitRootView {
    /// A Codex lead's or worker's role file for its new thread; the user's own tiles get none. Codex leads
    /// keep the user's global rules: Codex has no safe per-session switch for them (D2 report).
    func codexRole(_ sessionID: SessionID, directory: URL, isWorker: Bool) async -> String? {
        let isLead = isProjectLeadTile(sessionID)
        guard let role = CockpitRoleInstructions.role(
            isProjectLead: isLead, isWorker: isWorker || isWorkerTile(sessionID),
        ) else { return nil }
        return await CockpitRoleInstructions.text(for: role, directory: directory)
    }

    /// Writes an OpenCode tile's role file before its launch (start, resume); the user's own tiles get
    /// none and lose a stale one. Every later launch of the tile reads it (`roleInstructions`).
    func prepareOpenCodeRole(_ session: SessionID, account: AccountID, directory: URL, isWorker: Bool) async throws {
        let role = await CockpitRoleInstructions.openCodeRole(
            isProjectLead: isProjectLeadTile(session), isWorker: isWorker || isWorkerTile(session),
            directory: directory,
        )
        let configHome = OpenCodeSessionSupport.configHome(for: account, tile: session)
        try await Task.detached(priority: .userInitiated) {
            try OpenCodeSessionSupport.writeRole(role, configHome: configHome)
        }.value
    }
}
