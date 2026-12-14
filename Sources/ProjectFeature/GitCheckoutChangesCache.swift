import Foundation

/// The main checkout of a repository and its HEAD, against which a linked worktree's commits count.
/// `mainline` holds the default-branch tips (origin's HEAD, origin/main, main, master) resolved once
/// per repository, so a worktree based on a newer origin/main is not measured against whatever branch
/// the main checkout happens to be on.
public struct GitPrimaryCheckout: Equatable, Sendable {
    public let directory: URL
    public let head: String
    public let mainline: [String]

    public init(directory: URL, head: String, mainline: [String] = []) {
        self.directory = directory
        self.head = head
        self.mainline = mainline
    }
}

/// `GitParallelWork.changes` per checkout, read again only after its checkout or Git directory changed
/// (`GitCheckoutChangeClock`). Many sessions share one repository: its primary checkout is read once per
/// change of the Git directory, and a read already running for the same checkout or repository is joined
/// instead of started twice. Without a stamp (nothing watches the checkout) every call reads.
@MainActor
public final class GitCheckoutChangesCache {
    private let clock: GitCheckoutChangeClock
    private var entries: [String: (stamp: GitCheckoutChangeClock.Stamp, changes: CheckoutChanges)] = [:]
    private var primaries: [String: (stamp: GitCheckoutChangeClock.Stamp, primary: GitPrimaryCheckout)] = [:]
    private var reads: [String: Task<CheckoutChanges?, Never>] = [:]
    private var primaryReads: [String: Task<GitPrimaryCheckout?, Never>] = [:]

    public init(clock: GitCheckoutChangeClock) {
        self.clock = clock
    }

    public func changes(in directory: String, executor: any GitCommandExecuting) async -> CheckoutChanges? {
        // Taken before the read: a change during it leaves the kept result outdated, never current.
        let stamp = clock.stamp(GitCheckoutChangeClock.roots(ofCheckout: directory))
        if let stamp, let known = entries[directory], known.stamp == stamp {
            return known.changes
        }
        if let running = reads[directory] {
            return await running.value
        }
        let read = Task {
            await GitParallelWork.changes(in: URL(fileURLWithPath: directory), executor: executor) { checkout in
                await self.primary(of: checkout, executor: executor)
            }
        }
        reads[directory] = read
        let changes = await read.value
        reads[directory] = nil
        if let stamp, let changes {
            entries[directory] = (stamp, changes)
        } else {
            entries[directory] = nil
        }
        return changes
    }

    /// Forgets checkouts no pass asks for any more, and the repositories only they used.
    public func retain(_ directories: Set<String>) {
        entries = entries.filter { directories.contains($0.key) }
        let repositories = Set(entries.values.map(\.changes.repository))
        primaries = primaries.filter { repositories.contains($0.key) }
    }

    private func primary(of checkout: GitCheckoutSnapshot, executor: any GitCommandExecuting) async
        -> GitPrimaryCheckout? {
        let repository = checkout.commonDirectory
        let stamp = clock.stamp([repository])
        if let stamp, let known = primaries[repository], known.stamp == stamp {
            return known.primary
        }
        if let running = primaryReads[repository] {
            return await running.value
        }
        let directory = checkout.directory
        let read = Task { await GitParallelWork.primary(of: directory, executor: executor) }
        primaryReads[repository] = read
        let primary = await read.value
        primaryReads[repository] = nil
        if let stamp, let primary {
            primaries[repository] = (stamp, primary)
        } else {
            primaries[repository] = nil
        }
        return primary
    }
}
