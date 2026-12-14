import Foundation
import Observation

/// Presentation state for the existing Git workspace lifecycle; no process or storage in UI.
@Observable
@MainActor
public final class GitWorkspaceReviewController {
    public private(set) var worktrees: [GitWorktreeDescriptor] = []
    public var sourcePath: String
    public var targetPath = ""
    public private(set) var review: GitWorkspaceReview?
    public private(set) var preview: GitIntegrationPreview?
    public private(set) var diff: String?
    public private(set) var notice: String?
    public private(set) var isLoading = false
    public private(set) var isMutating = false
    private let repository: URL
    private let service: GitWorkspaceService
    private let authorize: @Sendable (GitWorkspaceReview) async -> Bool
    private let receiptPersistence: (any GitWorkspaceReviewReceiptPersistence)?
    private var generation: UInt64 = 0
    private var diffGeneration: UInt64 = 0

    public init(
        repository: URL, source: URL, executor: any GitCommandExecuting,
        authorize: @escaping @Sendable (GitWorkspaceReview) async -> Bool,
        receiptPersistence: (any GitWorkspaceReviewReceiptPersistence)? = nil,
    ) {
        self.repository = repository
        service = GitWorkspaceService(executor: executor)
        sourcePath = source.path
        self.authorize = authorize
        self.receiptPersistence = receiptPersistence
    }

    public var canIntegrate: Bool {
        guard let preview else { return false }
        return !isLoading && !isMutating && !preview.hasConflicts
            && !preview.review.commits.isEmpty
            && preview.review.source.isClean && preview.review.target.isClean
            && preview.review.target.branch != nil && sourcePath != targetPath
            && preview.review.source.directory.path == sourcePath
            && preview.review.target.directory.path == targetPath
            && worktrees.first(where: { $0.directory.path == targetPath })?.lockedReason == nil
    }

    public func loadWorktrees() async {
        guard !isMutating else { return }
        generation &+= 1
        let captured = generation
        isLoading = true
        review = nil
        preview = nil
        diff = nil
        notice = nil
        do {
            let result = try await service.worktrees(in: repository)
            guard generation == captured else { return }
            worktrees = result
            let paths = Set(worktrees.filter { !$0.isBare && $0.prunableReason == nil }.map(\.directory.path))
            if !paths.contains(sourcePath) {
                sourcePath = worktrees.first?.directory.path ?? ""
            }
            if !paths.contains(targetPath) {
                targetPath = worktrees.first?.directory.path ?? ""
            }
            await refresh()
        } catch {
            guard generation == captured else { return }
            notice = error.localizedDescription
            isLoading = false
        }
    }

    public func refresh() async {
        guard !isMutating, !sourcePath.isEmpty, !targetPath.isEmpty else { return }
        generation &+= 1
        let captured = generation
        let source = sourcePath
        let target = targetPath
        isLoading = true
        review = nil
        preview = nil
        diff = nil
        notice = nil
        do {
            let result = try await service.review(
                source: URL(fileURLWithPath: source), target: URL(fileURLWithPath: target),
            )
            let proposed = try await service.preview(result)
            guard generation == captured, sourcePath == source, targetPath == target else { return }
            review = result
            preview = proposed
            await rememberPreview(proposed, generation: captured)
        } catch {
            guard generation == captured else { return }
            notice = error.localizedDescription
        }
        if generation == captured {
            isLoading = false
        }
    }

    public func loadDiff(path: String?) async {
        diffGeneration &+= 1
        let captured = diffGeneration
        let reviewGeneration = generation
        diff = nil
        guard !isMutating, let path, let review else { return }
        do {
            let result = try await service.diff(path: path, review: review)
            guard diffGeneration == captured, generation == reviewGeneration else { return }
            diff = result.isEmpty ? "Keine Git-Änderung für diesen Pfad." : result
        } catch {
            guard diffGeneration == captured, generation == reviewGeneration else { return }
            diff = error.localizedDescription
        }
    }

    public func integrate() async {
        guard canIntegrate, let preview else { return }
        isMutating = true
        generation &+= 1
        notice = nil
        do {
            let result = try await service.integrate(preview, authorize: authorize)
            self.preview = nil
            review = nil
            diff = nil
            notice = "Commits in \(result.target.branch ?? result.target.head) integriert."
        } catch {
            self.preview = nil
            notice = error.localizedDescription
        }
        isMutating = false
    }
}

private extension GitWorkspaceReviewController {
    /// History describes observations; only the newly observed preview enables existing actions.
    func rememberPreview(_ proposed: GitIntegrationPreview, generation captured: UInt64) async {
        guard let receiptPersistence else { return }
        do {
            let previous = try await receiptPersistence.latest(
                source: proposed.review.source.directory, target: proposed.review.target.directory,
            )
            guard generation == captured else { return }
            try await receiptPersistence.save(GitWorkspaceReviewReceipt(preview: proposed))
            guard generation == captured else { return }
            if let previous {
                let stamp = previous.observedAt.formatted(date: .numeric, time: .shortened)
                let source = String(previous.sourceHead.prefix(10))
                let target = String(previous.targetHead.prefix(10))
                let state = previous.matchesGitPreview(proposed)
                    ? String(localized: "gleicher Git-Stand", bundle: .main)
                    : String(localized: "historischer Git-Stand", bundle: .main)
                notice = String(
                    localized: """
                    Vorheriger Git-Prüfstand vom \(stamp): Quelle \(source) · Ziel \(target), \(state). \
                    Aktuelle Vorschau gespeichert.
                    """,
                    bundle: .main,
                )
            } else {
                notice = String(localized: "Aktuelle Git-Vorschau gespeichert.", bundle: .main)
            }
        } catch {
            guard generation == captured else { return }
            notice = String(
                localized: "Git-Prüfstand konnte nicht gespeichert werden: \(error.localizedDescription)",
                bundle: .main,
            )
        }
    }
}
