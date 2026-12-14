import Foundation
import GitWorkspaceAdapter
import ProjectFeature

/// App composition supplies the single Git execution boundary; UI never constructs a process.
@MainActor
public enum CockpitGitWorkspace {
    private static var configured: (any GitCommandExecuting)?
    private static var monitor: GitCheckoutChangeMonitor?
    private static var watched: [String: Set<String>] = [:]
    /// Changes below the checkouts the passes watch; a Git answer is read again only after one.
    static let changes = GitCheckoutChangeClock()

    /// `observesChanges`: watch checkouts with FSEvents; without it every pass reads Git (tests).
    public static func configure(executor: any GitCommandExecuting, observesChanges: Bool = false) {
        configured = executor
        monitor = observesChanges ? GitCheckoutChangeMonitor(clock: changes) : nil
    }

    static var executor: any GitCommandExecuting {
        configured ?? UnavailableGitExecutor()
    }

    /// Watches `checkouts` and their Git directories for `consumer`, replacing what it watched before.
    static func watch(_ checkouts: [String], for consumer: String) {
        guard let monitor else { return }
        watched[consumer] = Set(checkouts.flatMap(GitCheckoutChangeClock.roots(ofCheckout:)))
        monitor.watch(watched.values.reduce(into: Set<String>()) { $0.formUnion($1) })
    }

    /// The stamp to keep with a Git answer about `checkout`; nil while nothing watches it.
    static func stamp(of checkout: String) -> GitCheckoutChangeClock.Stamp? {
        changes.stamp(GitCheckoutChangeClock.roots(ofCheckout: checkout))
    }
}

private struct UnavailableGitExecutor: GitCommandExecuting {
    func execute(_: GitCommandRequest) async throws -> GitCommandResult {
        throw GitExecutionError.unavailable
    }
}
