import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation

public extension AppServerSessionSource {
    func exportThreadTransfer(threadID: String) async throws -> CodexThreadTransferPackage {
        let client = try await appServerConnection()
        let thread = try await client.readThread(id: threadID).thread
        guard let path = thread.path else { throw CodexThreadTransferError.rolloutOutsideHome }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let sessions = sessionsDirectory.resolvingSymlinksInPath()
        guard file.path.hasPrefix(sessions.path + "/"), FileManager.default.fileExists(atPath: file.path) else {
            throw CodexThreadTransferError.rolloutOutsideHome
        }
        let goal = try await client.readGoal(threadID: threadID).map {
            CodexThreadGoalSnapshot(
                objective: $0.objective,
                state: CodexThreadGoalState(rawValue: $0.status.rawValue) ?? .paused,
                tokenBudget: $0.tokenBudget,
            )
        }
        return CodexThreadTransferPackage(
            threadID: threadID, rolloutFile: file,
            relativeRolloutPath: String(file.path.dropFirst(sessions.path.count + 1)), goal: goal,
        )
    }

    /// Places the rollout at the same relative path of this home, verifies that the server
    /// opens the thread under its original identity and recreates a goal only with explicit consent.
    func importThreadTransfer(_ package: CodexThreadTransferPackage) async throws {
        guard package.goal == nil || package.allowsNativeGoalRecreation else {
            throw CodexThreadTransferError.nativeGoalImportUnavailable
        }
        let components = package.relativeRolloutPath.split(separator: "/")
        guard !components.isEmpty, !components.contains(".."), package.relativeRolloutPath.hasSuffix(".jsonl") else {
            throw CodexThreadTransferError.rolloutOutsideHome
        }
        let destination = sessionsDirectory.appending(path: package.relativeRolloutPath)
        try Self.placeRollout(package.rolloutFile, at: destination)
        let client = try await appServerConnection()
        // Rollouts of long goals reach gigabytes; opening them takes longer than a normal request.
        guard let opened = try? await client.request(
            method: "thread/read", params: ThreadReadParams(threadId: package.threadID, includeTurns: false),
            as: ThreadReadResult.self, timeout: .seconds(300),
        ), opened.thread.id == package.threadID else {
            throw CodexThreadTransferError.targetCannotReadThread
        }
        if let goal = package.goal, let status = ThreadGoalStatus(rawValue: goal.state.rawValue) {
            _ = try await client.setGoal(.init(
                threadId: package.threadID, objective: goal.objective, status: status, tokenBudget: goal.tokenBudget,
            ))
        }
    }

    func configureTransferredThread(threadID: String, model: String, reasoningEffort: String) async throws {
        try await prepareTransferredThread(threadID: threadID, model: model, reasoningEffort: reasoningEffort)
    }

    func configureTransferredThread(
        threadID: String, model: String, reasoningEffort: String,
        permissions: SessionPermissionConfiguration, configuration: Data,
    ) async throws {
        try await prepareTransferredThread(
            threadID: threadID, model: model, reasoningEffort: reasoningEffort,
            permissions: permissions, configuration: configuration,
        )
    }

    private func prepareTransferredThread(
        threadID: String, model: String, reasoningEffort: String,
        permissions: SessionPermissionConfiguration? = nil, configuration: Data? = nil,
    ) async throws {
        let isolated = isolatedHandoffSource()
        do {
            let client = try await isolated.appServerConnection()
            try await isolated.configureTransfer(
                client, threadID: threadID, model: model, effort: reasoningEffort,
                permissions: permissions, configuration: configuration,
            )
            guard await client.stop() else {
                throw CodexAppServerError.invalidMessage("transfer_writer_did_not_exit")
            }
        } catch {
            await isolated.stop()
            throw error
        }
    }

    private func configureTransfer(
        _ client: CodexAppServerClient, threadID: String, model: String, effort reasoningEffort: String,
        permissions: SessionPermissionConfiguration?, configuration: Data?,
    ) async throws {
        let stagedGoal = try await client.readGoal(threadID: threadID)
        if let permissions {
            guard let configuration else { throw CodexThreadTransferError.unavailable }
            let thread = try await client.readThread(id: threadID).thread
            guard thread.status.objectValue?["type"]?.stringValue == "notLoaded"
            else { throw CodexThreadTransferError.targetCannotReadThread }
            let config = try Self.nativeStartConfiguration(
                JSONDecoder().decode([String: JSONValue].self, from: configuration), model: model,
                reasoningEffort: reasoningEffort,
            )
            let target = try await client.resumeThread(
                id: threadID, model: model, excludeTurns: true,
                approvalPolicy: permissions.approvalPolicy.rawValue, sandbox: permissions.sandboxMode.rawValue,
                config: config, timeout: .seconds(300),
            )
            guard target.thread.id == threadID, target.model == model, target.reasoningEffort == reasoningEffort,
                  target.approvalPolicy?.stringValue == permissions.approvalPolicy.rawValue,
                  target.sandbox?.objectValue?["type"]?.stringValue == Self.sandboxType(permissions.sandboxMode)
            else { throw CodexThreadTransferError.targetCannotReadThread }
        } else {
            try await configureTransferredModel(
                client,
                threadID: threadID,
                model: model,
                reasoningEffort: reasoningEffort,
            )
        }
        if stagedGoal?.status == .paused {
            guard try await client.readGoal(threadID: threadID)?.status == .paused else {
                throw CodexThreadTransferError.targetCannotReadThread
            }
        }
    }

    private func configureTransferredModel(
        _ client: CodexAppServerClient, threadID: String, model: String, reasoningEffort: String,
    ) async throws {
        do {
            let updated = try await client.updateThreadSettings(id: threadID, model: model, effort: reasoningEffort)
            guard updated.threadId == threadID,
                  updated.threadSettings.model == model,
                  updated.threadSettings.effort == reasoningEffort
            else { throw CodexThreadTransferError.targetCannotReadThread }
        } catch let error as CodexAppServerError where error.isUnloadedThread {
            let target = try await client.resumeThread(
                id: threadID, model: model, excludeTurns: true,
                config: ["model_reasoning_effort": .string(reasoningEffort)], timeout: .seconds(300),
            )
            guard target.model == model, target.reasoningEffort == reasoningEffort
            else { throw CodexThreadTransferError.targetCannotReadThread }
        }
    }

    func setThreadGoalStatus(threadID: String, status: CodexThreadGoalState) async throws {
        guard let mapped = ThreadGoalStatus(rawValue: status.rawValue) else { return }
        let client = try await appServerConnection()
        guard try await client.readGoal(threadID: threadID) != nil else { return }
        _ = try await client.setGoalStatus(threadID: threadID, status: mapped, origin: .automatic)
    }

    /// Clones the rollout (instant on APFS) into a temporary file and moves it into place. An
    /// existing copy is only replaced when it is an older state of the same rollout.
    static func placeRollout(_ source: URL, at destination: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) {
            guard try isPrefix(destination, of: source) else {
                throw CodexThreadTransferError.targetAlreadyHasDifferentThread
            }
        }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destination.deletingLastPathComponent().appending(path: ".transfer-\(UUID().uuidString).jsonl")
        try manager.copyItem(at: source, to: staging)
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: destination)
        }
    }

    /// Streams the complete existing file: an older rollout is a byte-for-byte prefix only.
    static func isPrefix(_ existing: URL, of source: URL) throws -> Bool {
        let manager = FileManager.default
        let existingSize = try (manager.attributesOfItem(atPath: existing.path)[.size] as? NSNumber)?.intValue ?? 0
        let sourceSize = try (manager.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.intValue ?? 0
        guard existingSize <= sourceSize else { return false }
        let left = try FileHandle(forReadingFrom: existing)
        let right = try FileHandle(forReadingFrom: source)
        defer { try? left.close(); try? right.close() }
        while true {
            let leftChunk = try left.read(upToCount: 1 << 20) ?? Data()
            guard !leftChunk.isEmpty else { return true }
            guard try leftChunk == (right.read(upToCount: leftChunk.count) ?? Data()) else { return false }
        }
    }

    private var sessionsDirectory: URL {
        profile.historyDirectory.appending(path: "sessions", directoryHint: .isDirectory)
    }
}
