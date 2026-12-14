import CockpitInboxFeature
import Foundation
import GitWorkspaceAdapter
import ProjectFeature
import ReleaseChannelFeature
import SwiftUI

@MainActor
enum CockpitSessionBranchComposition {
    static func make() -> CockpitSessionBranchController {
        let executor = GitProcessExecutor()
        return CockpitSessionBranchController { path in
            try await observe(path, executor: executor)
        }
    }

    private static func observe(
        _ path: String, executor: any GitCommandExecuting,
    ) async throws -> CockpitSessionBranchStatus {
        let directory = URL(fileURLWithPath: path)
        let before = try await read(directory, ["symbolic-ref", "--quiet", "--short", "HEAD"], executor: executor)
        guard [0, 1].contains(before.status) else { throw GitExecutionError.unavailable }
        let branch = before.status == 0 ? text(before.stdout) : nil
        let head = try await read(directory, ["rev-parse", "--verify", "HEAD"], executor: executor)
        guard head.status == 0 || (head.status == 128 && branch != nil) else { throw GitExecutionError.unavailable }
        let directories = try await read(
            directory, ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"], executor: executor,
        )
        let paths = text(directories.stdout).split(separator: "\n").map(String.init)
        guard directories.status == 0, paths.count == 2 else { throw GitExecutionError.incompleteOutput }
        let after = try await read(directory, ["symbolic-ref", "--quiet", "--short", "HEAD"], executor: executor)
        let confirmedHead = try await read(directory, ["rev-parse", "--verify", "HEAD"], executor: executor)
        guard before.status == after.status, before.stdout == after.stdout,
              head.status == confirmedHead.status, head.stdout == confirmedHead.stdout else {
            throw GitWorkspaceError.staleReview
        }
        return .init(
            branch: branch, head: head.status == 0 ? text(head.stdout) : nil,
            linkedWorktree: URL(fileURLWithPath: paths[0]).standardizedFileURL
                != URL(fileURLWithPath: paths[1]).standardizedFileURL,
            observedAt: Date(),
        )
    }

    private static func read(
        _ directory: URL, _ arguments: [String], executor: any GitCommandExecuting,
    ) async throws -> GitCommandResult {
        let result = try await executor.execute(.init(
            directory: directory, arguments: arguments, timeout: 2, outputLimit: 4096,
        ))
        guard !result.stdoutTruncated, !result.stderrTruncated else { throw GitExecutionError.incompleteOutput }
        return result
    }

    private static func text(_ data: Data) -> String {
        (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension EnvironmentValues {
    @Entry var sessionBranchController: CockpitSessionBranchController?
}
