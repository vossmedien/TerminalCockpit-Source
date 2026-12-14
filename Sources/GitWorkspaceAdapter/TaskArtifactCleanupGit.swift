import CockpitInboxFeature
import CryptoKit
import Foundation
import ProjectFeature

public struct TaskArtifactCleanupExecutor: TaskArtifactCleanupExecuting {
    private let git: any GitCommandExecuting

    public init(git: any GitCommandExecuting) {
        self.git = git
    }

    public func execute(
        _ artifact: TaskArtifactCleanupArtifact, manifest: TaskArtifactCleanupManifest,
        registeredAt: TimeInterval, reconcileOnly: Bool,
        authorize: @escaping TaskArtifactCleanupAuthorization,
    ) async -> TaskArtifactCleanupEffect {
        do {
            try manifest.validate()
            try await authorize()
            let delivery = try await TaskArtifactCleanupSystem.run("delivery", manifest: manifest, artifact: artifact)
            try delivery.requireReadable()
            try await verifyIntegration(manifest)
            if artifact.kind == .worktree {
                return await retireWorktree(
                    artifact,
                    manifest: manifest,
                    reconcileOnly: reconcileOnly,
                    authorize: authorize,
                )
            }
            let result = try await TaskArtifactCleanupSystem.run(
                reconcileOnly ? "reconcile" : "remove", manifest: manifest, artifact: artifact,
                registeredAt: registeredAt, authorize: authorize,
            )
            let space = space(result, artifact: artifact)
            if let phase = result.phase {
                return .init(phase, detail: result.detail ?? "Ursprünglicher Objektstatus ungeklärt.", space: space)
            }
            guard result.present == false else { throw TaskArtifactCleanupError.unknown }
            return .init(
                .absentAfterUncertainEffect,
                detail: "Objekt bereits physisch abwesend; keine Löschung wiederholt.",
            )
        } catch {
            return failure(error)
        }
    }
}

private extension TaskArtifactCleanupExecutor {
    func verifyIntegration(_ manifest: TaskArtifactCleanupManifest) async throws {
        let repository = URL(fileURLWithPath: manifest.repository)
        let current = try await GitWorkspaceService(executor: git).inspect(repository)
        let mainRef = "refs/heads/" + manifest.defaultBranch
        guard current.directory.path == manifest.repository, current.branch == manifest.defaultBranch,
              try await text(repository, ["rev-parse", "--verify", mainRef]) == current.head else {
            throw TaskArtifactCleanupGuard(
                detail: "Kanonischer Defaultbranch geändert; Integrationsowner muss zuordnen.",
            )
        }
        let remote = try await text(repository, ["ls-remote", "--symref", "origin", "HEAD", mainRef])
        let lines = remote.split(separator: "\n").map(String.init)
        guard lines.contains("ref: \(mainRef)\tHEAD"), lines.contains("\(current.head)\t\(mainRef)"),
              try await command(repository, [
                  "merge-base", "--is-ancestor", manifest.sourceHead, manifest.delivery.revision,
              ]).status == 0,
              try await command(repository, [
                  "merge-base", "--is-ancestor", manifest.delivery.revision, current.head,
              ]).status == 0 else {
            throw TaskArtifactCleanupGuard(
                detail: "Sourcepaket nicht vollständig integriert/gepusht/geliefert; Owner behält Quellen.",
            )
        }
        if manifest.delivery.kind == .exportedFile {
            guard let path = manifest.delivery.sourceRelativePath else { throw TaskArtifactCleanupError.invalid }
            // The existing Git port bounds blobs to 1 MiB; larger deliverables need a streaming port.
            let blob = try await command(repository, ["cat-file", "blob", manifest.delivery.revision + ":" + path])
            guard blob.status == 0,
                  SHA256.hash(data: blob.stdout).map({ String(format: "%02x", $0) }).joined() == manifest.delivery
                  .sha256
            else {
                throw TaskArtifactCleanupGuard(detail: "Gelieferte Datei ist nicht der integrierte Original-Gitblob.")
            }
        }
    }

    func retireWorktree(
        _ artifact: TaskArtifactCleanupArtifact, manifest: TaskArtifactCleanupManifest, reconcileOnly: Bool,
        authorize: @escaping TaskArtifactCleanupAuthorization,
    ) async -> TaskArtifactCleanupEffect {
        var effectBegan = false
        do {
            let before = try await TaskArtifactCleanupSystem.run("probe", manifest: manifest, artifact: artifact)
            try before.requireReadable()
            if let resolved = try await reconcileWorktree(
                artifact,
                manifest: manifest,
                probe: before,
                only: reconcileOnly,
            ) {
                return resolved
            }
            if before.present == true {
                effectBegan = true
                try await removeWorktree(artifact, manifest: manifest, authorize: authorize)
            }
            _ = try await requireAbsentWorktree(artifact, manifest: manifest)
            effectBegan = true
            try await removeBranch(artifact, manifest: manifest, authorize: authorize)
            let after = try await requireAbsentWorktree(artifact, manifest: manifest)
            let measured = before.freeBytes.flatMap { old in
                after.freeBytes.map { TaskArtifactCleanupSpace(
                    host: .developmentMac, volumeUUID: artifact.identity.volumeUUID, before: old, after: $0,
                ) }
            }
            return .init(
                .removed,
                detail: "Eigener Worktree und Taskbranch normal mit Git entfernt; beide Postconditions bestätigt.",
                space: measured,
            )
        } catch {
            return failure(error, uncertain: effectBegan)
        }
    }

    func reconcileWorktree(
        _ artifact: TaskArtifactCleanupArtifact, manifest: TaskArtifactCleanupManifest,
        probe: TaskArtifactCleanupProbe, only: Bool,
    ) async throws -> TaskArtifactCleanupEffect? {
        let repository = URL(fileURLWithPath: manifest.repository)
        let trees = try await GitWorkspaceService(executor: git).worktrees(in: repository)
        guard trees.first?.directory.path == manifest.repository, let branch = artifact.branch else {
            throw TaskArtifactCleanupError.stale
        }
        let ref = try await command(repository, ["show-ref", "--verify", "--quiet", "refs/heads/" + branch])
        if probe.present == false, ref.status == 1, !trees.contains(where: { $0.directory.path == artifact.path }) {
            return .init(.absentAfterUncertainEffect, detail: "Worktree und Taskbranch bereits abwesend; kein Replay.")
        }
        guard ref.status == 0,
              try await text(repository, ["rev-parse", "--verify", "refs/heads/" + branch]) == manifest.sourceHead,
              !trees.contains(where: { $0.branch == branch && $0.directory.path != artifact.path }) else {
            throw TaskArtifactCleanupGuard(
                detail: "Taskbranch geändert oder fremd verwendet; ursprünglicher Owner muss freigeben.",
            )
        }
        if probe.present == true {
            guard !only else { throw TaskArtifactCleanupError.unknown }
            try await validateWorktree(artifact, manifest: manifest)
        } else if only {
            return .init(
                .held,
                detail: "Worktree physisch abwesend; exakter Branch bleibt. "
                    + "Gezielter Handback darf nur Branchentfernung fortsetzen.",
            )
        }
        return nil
    }

    func removeWorktree(
        _ artifact: TaskArtifactCleanupArtifact, manifest: TaskArtifactCleanupManifest,
        authorize: @escaping TaskArtifactCleanupAuthorization,
    ) async throws {
        _ = try await mutate(URL(fileURLWithPath: manifest.repository), ["worktree", "remove", "--", artifact.path]) {
            try await authorize()
            try await verifyIntegration(manifest)
            try await validateWorktree(artifact, manifest: manifest)
            let check = try await TaskArtifactCleanupSystem.run("probe", manifest: manifest, artifact: artifact)
            try check.requireReadable()
            guard check.present == true else { throw TaskArtifactCleanupError.stale }
        }
    }

    func removeBranch(
        _ artifact: TaskArtifactCleanupArtifact, manifest: TaskArtifactCleanupManifest,
        authorize: @escaping TaskArtifactCleanupAuthorization,
    ) async throws {
        guard let branch = artifact.branch else { throw TaskArtifactCleanupError.invalid }
        let repository = URL(fileURLWithPath: manifest.repository), service = GitWorkspaceService(executor: git)
        _ = try await mutate(repository, ["branch", "-d", "--", branch]) {
            try await authorize()
            try await verifyIntegration(manifest)
            guard try await text(repository, ["rev-parse", "--verify", "refs/heads/" + branch]) == manifest.sourceHead,
                  try await !(service.worktrees(in: repository)).contains(where: { $0.branch == branch })
            else { throw TaskArtifactCleanupError.stale }
        }
        guard try await command(repository, ["show-ref", "--verify", "--quiet", "refs/heads/" + branch]).status == 1
        else {
            throw TaskArtifactCleanupError.unknown
        }
    }

    func requireAbsentWorktree(
        _ artifact: TaskArtifactCleanupArtifact, manifest: TaskArtifactCleanupManifest,
    ) async throws -> TaskArtifactCleanupProbe {
        let probe = try await TaskArtifactCleanupSystem.run("probe", manifest: manifest, artifact: artifact)
        try probe.requireReadable()
        guard probe.present == false,
              try await !(GitWorkspaceService(executor: git).worktrees(in: URL(fileURLWithPath: manifest.repository)))
              .contains(where: { $0.directory.path == artifact.path }) else { throw TaskArtifactCleanupError.unknown }
        return probe
    }

    func validateWorktree(
        _ artifact: TaskArtifactCleanupArtifact, manifest: TaskArtifactCleanupManifest,
    ) async throws {
        let repository = URL(fileURLWithPath: manifest.repository), directory = URL(fileURLWithPath: artifact.path)
        let service = GitWorkspaceService(executor: git)
        let root = try await service.inspect(repository), source = try await service.inspect(directory)
        let tree = try await service.worktrees(in: repository).first { $0.directory.path == artifact.path }
        guard source.commonDirectory == root.commonDirectory, source.directory == directory,
              source.head == manifest.sourceHead, source.branch == artifact.branch, source.isClean,
              tree?.lockedReason == nil, tree?.prunableReason == nil, tree?.head == source.head,
              tree?.branch == artifact.branch, tree?.isBare == false,
              try await command(directory, ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"]).stdout
              .isEmpty
        else {
            throw TaskArtifactCleanupGuard(
                detail: "Worktree hat offene/ignorierte Quellen, Originalbelege oder geänderte Gitbindung.",
            )
        }
    }

    func command(_ directory: URL, _ arguments: [String]) async throws -> GitCommandResult {
        let result = try await git.execute(.init(directory: directory, arguments: arguments))
        guard !result.stdoutTruncated, !result.stderrTruncated else { throw GitExecutionError.incompleteOutput }
        return result
    }

    func text(_ directory: URL, _ arguments: [String]) async throws -> String {
        let result = try await command(directory, arguments)
        guard result.status == 0 else { throw TaskArtifactCleanupError.stale }
        guard let value = String(bytes: result.stdout, encoding: .utf8)
        else { throw GitExecutionError.incompleteOutput }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func mutate(
        _ directory: URL, _ arguments: [String], authorize: @escaping TaskArtifactCleanupAuthorization,
    ) async throws -> GitCommandResult {
        let result = try await git.execute(.init(
            directory: directory, arguments: arguments, timeout: 60, changesRepository: true,
            authorizeAsyncLaunch: {
                do { try await authorize() }
                catch { throw TaskArtifactCleanupGuard(detail: error.localizedDescription, beforeLaunch: true) }
            },
        ))
        guard result.status == 0, !result.stdoutTruncated, !result.stderrTruncated else {
            throw TaskArtifactCleanupError.unknown
        }
        return result
    }

    func space(_ value: TaskArtifactCleanupProbe, artifact: TaskArtifactCleanupArtifact) -> TaskArtifactCleanupSpace? {
        guard let before = value.before, let after = value.after, let volume = value.volumeUUID else { return nil }
        return .init(host: artifact.host, volumeUUID: volume, before: before, after: after)
    }

    func failure(_ error: any Error, uncertain: Bool = false) -> TaskArtifactCleanupEffect {
        if let refusal = error as? TaskArtifactCleanupGuard, refusal.beforeLaunch {
            return .init(.held, detail: refusal.detail)
        }
        let detail = (error as? TaskArtifactCleanupGuard)?.detail ?? error.localizedDescription
        return .init(uncertain || error as? TaskArtifactCleanupError == .unknown ? .unknown : .held, detail: detail)
    }
}
