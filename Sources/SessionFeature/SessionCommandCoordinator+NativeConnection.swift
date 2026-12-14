import CodexAPI
import CoreDomain
import Foundation
import MemoryFeature

public extension SessionCommandCoordinator {
    /// Configure a new native thread in the existing per-session backend before its TUI resumes.
    /// Remote CLI config forwarding omits memory/developer settings in Codex 0.160.1.
    /// `role`: the lead's or worker's role file (D2b), after the standing instruction. Codex builds developer
    /// instructions into a thread when it first runs, so a resumed thread keeps the ones it started with.
    func startRemote(
        accountID: AccountID, workingDirectory: URL, connection: CodexNativeSessionConnection,
        model: String?, reasoningEffort: String?, permissions: SessionPermissionConfiguration,
        memory: MemoryPackConfiguration, coordinationOnly: Bool = false, role: String? = nil,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> CodexSessionLaunch {
        try requireProjectWork(accountID: accountID)
        let sessionCommander = try commander(for: accountID)
        guard let native = sessionCommander as? any CodexNativeQuestionConnecting else {
            throw CodexInstructionSourceError.runtimeUnavailable
        }
        // Pre-trust the project/worktree in config.toml so Codex starts without a trust prompt (TC#270).
        await CodexWorkspaceTrust.trust(
            workingDirectory, codexHomePath: sessionCommander.runtime.environment["CODEX_HOME"],
        )
        let memoryConfiguration = try orchestrationMemoryConfiguration(for: memory)
        let configuration = try await native.nativeSessionConfiguration(
            memoryConfiguration, coordinationOnly: coordinationOnly,
        )
        let created = try await native.startRemoteSession(
            connection: connection, workingDirectory: workingDirectory, model: model, reasoningEffort: reasoningEffort,
            permissions: permissions, configuration: configuration,
            developerInstructions: Self.joinedInstructions(nativeDeveloperInstructions, role), authorize: authorize,
        )
        return try await remoteLaunch(.init(
            session: created, accountID: accountID,
            configuration: .init(model: model, reasoning: reasoningEffort, permissions: permissions, memory: memory),
            arguments: connection.arguments, environment: connection.environment,
        ))
    }

    func nativeRemoteSessionConfiguration(
        accountID: AccountID, threadID: String, memory: MemoryPackConfiguration, coordinationOnly: Bool = false,
    ) async throws -> Data {
        let configuration = try orchestrationMemoryConfiguration(for: memory)
        guard let native = try await threadCommander(accountID: accountID, threadID: threadID)
            as? any CodexNativeQuestionConnecting else { throw CodexInstructionSourceError.runtimeUnavailable }
        return try await native.nativeSessionConfiguration(configuration, coordinationOnly: coordinationOnly)
    }

    func bindNativeQuestionSession(
        accountID: AccountID, threadID: String, connection: CodexNativeSessionConnection,
    ) async throws {
        guard let native = try await threadCommander(accountID: accountID, threadID: threadID)
            as? any CodexNativeQuestionConnecting else { throw CodexInstructionSourceError.runtimeUnavailable }
        try await native.bindNativeQuestionSession(threadID: threadID, connection: connection)
    }

    func answerNativeAsyncQuestion(
        accountID: AccountID, threadID: String, occurrenceID: String, connectionID: String, answer: String,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try requireProjectWork(accountID: accountID)
        guard let native = try await threadCommander(accountID: accountID, threadID: threadID)
            as? any CodexNativeQuestionConnecting else { throw CodexInstructionSourceError.runtimeUnavailable }
        return try await native.answerNativeAsyncQuestion(
            threadID: threadID, occurrenceID: occurrenceID, connectionID: connectionID, answer: answer,
            authorize: authorize,
        )
    }

    func nativeAsyncQuestionEvents(
        accountID: AccountID, threadID: String,
    ) async throws -> AsyncStream<CodexNativeWaitingSnapshot>? {
        guard let native = try await threadCommander(accountID: accountID, threadID: threadID)
            as? any CodexNativeQuestionConnecting else { return nil }
        return await native.nativeAsyncQuestionEvents(threadID: threadID)
    }

    func answerNativeApproval(
        accountID: AccountID, threadID: String, occurrenceID: String, connectionID: String, allow: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try requireProjectWork(accountID: accountID)
        guard let responder = try await threadCommander(accountID: accountID, threadID: threadID)
            as? any CodexNativeApprovalAnswering else { throw CodexInstructionSourceError.runtimeUnavailable }
        return try await responder.answerNativeApproval(
            threadID: threadID, occurrenceID: occurrenceID, connectionID: connectionID, allow: allow,
            authorize: authorize,
        )
    }
}

/// Codex CLI asks once per folder/worktree whether to trust it; CLI `-c` overrides do not suppress
/// that prompt (measured on codex-cli 0.174.0), whereas `[projects."<realpath>"]` with
/// `trust_level = "trusted"` in `$CODEX_HOME/config.toml` starts straight into the composer (TC#270).
/// Only a Cockpit-managed account home gets the entry, and only for the started folder; the user's own
/// `~/.codex/config.toml` is never written, so an existing-local account keeps the marked Return fallback.
public enum CodexWorkspaceTrust {
    private static let lock = NSLock()
    public static let userCodexHome = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".codex", directoryHint: .isDirectory)

    public static func trust(_ directory: URL, codexHomePath: String?, userHome: URL = userCodexHome) async {
        guard let codexHomePath, !codexHomePath.isEmpty else { return }
        let targetPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let homeURL = URL(fileURLWithPath: codexHomePath, isDirectory: true)
        _ = await Task.detached(priority: .utility) {
            trustSynchronously(path: targetPath, codexHome: homeURL, userHome: userHome)
        }.value
    }

    @discardableResult
    public static func trustSynchronously(path: String, codexHome: URL, userHome: URL = userCodexHome) -> Bool {
        guard !isUserHome(codexHome, userHome: userHome) else { return false }
        lock.lock()
        defer { lock.unlock() }
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: codexHome.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        let configURL = codexHome.appending(path: "config.toml", directoryHint: .notDirectory)
        if let attrs = try? manager.attributesOfItem(atPath: configURL.path),
           attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            return false
        }
        let existing: String
        if manager.fileExists(atPath: configURL.path) {
            guard let content = try? String(contentsOf: configURL, encoding: .utf8) else { return false }
            existing = content
        } else {
            existing = ""
        }
        guard let updated = appendingTrustEntry(in: existing, path: path) else { return false }
        // The replacement keeps the file's own permissions; a new file is the owner's alone.
        let permissions = (try? manager.attributesOfItem(atPath: configURL.path))?[.posixPermissions] ?? 0o600
        do {
            try Data(updated.utf8).write(to: configURL, options: .atomic)
            try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: configURL.path)
            return true
        } catch {
            return false
        }
    }

    /// Returns the updated TOML string, or nil when the file names this path anywhere already: any decision is
    /// kept, and a section spelled another way (quotes, dotted keys) never gets a duplicate Codex cannot parse.
    static func appendingTrustEntry(in toml: String, path: String) -> String? {
        let header = "[projects.\(tomlString(path))]"
        guard !toml.contains(path), !toml.contains(tomlString(path)),
              path.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        let prefix = toml.isEmpty || toml.hasSuffix("\n") ? toml : toml + "\n"
        return prefix + "\(header)\ntrust_level = \"trusted\"\n"
    }

    static func isUserHome(_ codexHome: URL, userHome: URL) -> Bool {
        // Case folded: the default APFS volume treats `~/.CODEX` as the same folder.
        codexHome.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            == userHome.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
    }

    private static func tomlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
