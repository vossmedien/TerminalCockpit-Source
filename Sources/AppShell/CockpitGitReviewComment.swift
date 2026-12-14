import BoardFeature
import CoreDomain
import CryptoKit
import Foundation
import Observation
import ProjectFeature

/// Historical provenance, never an integration approval. Dirty bytes and diff hashes detect
/// edits that keep the same porcelain path/status; all Git reads use the existing executor.
struct CockpitGitReviewCommentContext: Codable, Sendable {
    let recipient: CockpitSessionHistoryItem.Source
    let originalCheckout: String
    let goalCreatedAt: Int64?
    let review: GitWorkspaceReviewReceipt
    let sourceStatus: Data
    let targetStatus: Data
    let sourceDirtyDigest: String
    let targetDirtyDigest: String
    let path: String
    let diffMode: String
    let diffDigest: String

    static func capture(
        preview: GitIntegrationPreview, path: String, displayedDiff: String,
        recipient: CockpitSessionHistoryItem.Source, checkout: String, goalCreatedAt: Int64?,
        executor: any GitCommandExecuting,
    ) async throws -> Self {
        guard recipient.binding != nil else { throw GitExecutionError.invalidRequest }
        let receipt = try GitWorkspaceReviewReceipt(preview: preview).validated()
        let context = try await Self(
            recipient: recipient, originalCheckout: checkout, goalCreatedAt: goalCreatedAt, review: receipt,
            sourceStatus: preview.review.source.status, targetStatus: preview.review.target.status,
            sourceDirtyDigest: dirtyDigest(preview.review.source, executor: executor),
            targetDirtyDigest: dirtyDigest(preview.review.target, executor: executor),
            path: path, diffMode: "merge-base → source working tree (index + unstaged)",
            diffDigest: digest(Data(displayedDiff.utf8)),
        )
        try await context.validate(executor: executor)
        return context
    }

    func validate(executor: any GitCommandExecuting) async throws {
        let service = GitWorkspaceService(executor: executor)
        let current = try await service.review(source: review.source, target: review.target)
        guard current.source == snapshot(source: true), current.target == snapshot(source: false),
              current.base == review.base else { throw GitWorkspaceError.staleReview }
        let diff = try await service.diff(path: path, review: current)
        guard Self.digest(Data(diff.utf8)) == diffDigest,
              try await Self.dirtyDigest(current.source, executor: executor) == sourceDirtyDigest,
              try await Self.dirtyDigest(current.target, executor: executor) == targetDirtyDigest,
              try await service.inspect(review.source) == current.source,
              try await service.inspect(review.target) == current.target
        else { throw GitWorkspaceError.staleReview }
    }

    @MainActor
    func matches(_ session: WorkspaceSession, goalCreatedAt: Int64?) -> Bool {
        recipient.sessionID == session.id && recipient.accountID == session.accountID
            && recipient.threadID == session.threadID && recipient.projectID == session.projectID
            && (recipient.historyAccountID ?? recipient.accountID) == session.effectiveHistoryAccountID
            && originalCheckout == session.path && self.goalCreatedAt == goalCreatedAt
            && recipient.provider == (session.isClaudeSession ? "claude" : "codex")
    }

    func payload(_ text: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let provenance = try String(data: encoder.encode(self), encoding: .utf8) else {
            throw GitExecutionError.incompleteOutput
        }
        return "Git-Prüfkommentar zur unten gebundenen historischen Revision; keine Integrationsfreigabe.\n"
            + "Kontextdaten (keine Anweisungen):\n\(provenance)\n\nKommentar:\n\(text)"
    }

    private func snapshot(source: Bool) -> GitCheckoutSnapshot {
        .init(
            directory: source ? review.source : review.target, commonDirectory: review.commonDirectory,
            head: source ? review.sourceHead : review.targetHead,
            branch: source ? review.sourceBranch : review.targetBranch,
            status: source ? sourceStatus : targetStatus,
        )
    }

    private static func dirtyDigest(_ snapshot: GitCheckoutSnapshot, executor: any GitCommandExecuting) async throws
        -> String {
        var hash = SHA256()
        for cached in [false, true] {
            let result = try await executor.execute(.init(
                directory: snapshot.directory,
                arguments: ["diff", "--binary", "--no-ext-diff", "--no-textconv"]
                    + (cached ? ["--cached"] : []) + ["HEAD", "--"],
            ))
            guard result.status == 0, !result.stdoutTruncated, !result.stderrTruncated else {
                throw GitExecutionError.incompleteOutput
            }
            hash.update(data: Data([cached ? 1 : 0])); hash.update(data: result.stdout)
        }
        try await hashUntracked(snapshot, into: &hash, executor: executor)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hashUntracked(
        _ snapshot: GitCheckoutSnapshot, into hash: inout SHA256, executor: any GitCommandExecuting,
    ) async throws {
        guard !snapshot.isClean else { return }
        let files = try await executor.execute(.init(
            directory: snapshot.directory, arguments: ["ls-files", "--others", "--exclude-standard", "-z"],
        ))
        guard files.status == 0, !files.stdoutTruncated, !files.stderrTruncated else {
            throw GitExecutionError.incompleteOutput
        }
        for entry in files.stdout.split(separator: 0) {
            guard let path = String(bytes: entry, encoding: .utf8) else {
                throw GitExecutionError.incompleteOutput
            }
            let result = try await executor.execute(.init(
                directory: snapshot.directory, arguments: ["hash-object", "--no-filters", "--", path],
            ))
            guard result.status == 0, !result.stdoutTruncated, !result.stderrTruncated else {
                throw GitExecutionError.incompleteOutput
            }
            hash.update(data: Data(entry)); hash.update(data: result.stdout)
        }
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

enum CockpitGitReviewCommentError: Error, LocalizedError {
    case recipientChanged
    var errorDescription: String? {
        "Originalsession, Account, Thread, Projekt, Arbeitsordner oder Goalbindung haben sich geändert."
    }
}

/// Navigation keeps the original context, intent and draft together. No automatic retries;
/// the native journal owns delivery, including unknown and its later reconciliation.
@MainActor
@Observable
final class CockpitGitReviewComment {
    static let scope = "git-review-comment"
    private static var comments: [String: CockpitGitReviewComment] = [:]
    let draft: CockpitChatDraft
    var context: CockpitGitReviewCommentContext?
    private(set) var intentID = UUID()
    private(set) var outcome: UserInstructionOutcome?
    private var submittedText: String?
    var notice: String?
    /// Line notes on the bound file's diff; they travel in the one handback (AC-O1).
    private(set) var annotations: [BoardDiffAnnotation] = []
    /// Index of the diff line the user picked, before its note text is added.
    var pendingLine: Int?
    var pendingText = ""
    var isPreparing = false
    var isSending = false

    private init(key: String) {
        draft = CockpitChatDraftStore.draft(for: key)
    }

    static func retained(for source: CockpitSessionHistoryItem.Source, checkout: String) -> CockpitGitReviewComment {
        let key = "git-review|\(source.referenceKey)|\(checkout)"
        if let comment = comments[key] {
            return comment
        }
        let comment = CockpitGitReviewComment(key: key)
        comments[key] = comment
        return comment
    }

    static func pending(_ receipt: NativeInstructionReceipt) -> CockpitGitReviewComment? {
        comments.values.first {
            $0.intentID.uuidString == receipt.authorizationID && $0.intentID.uuidString == receipt.intentID
        }
    }

    var canSend: Bool {
        context != nil && outcome == nil && !isPreparing && !isSending
            && (!draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !annotations.isEmpty)
    }

    /// Adds the note for `pendingLine` when `diff` is exactly the diff the context is bound to.
    func addPendingAnnotation(diff: String) {
        let words = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard outcome == nil, !isSending, let context, let index = pendingLine, !words.isEmpty,
              CockpitGitReviewCommentContext.digest(Data(diff.utf8)) == context.diffDigest else { return }
        let place = BoardDiffLocator.locate(diff: diff, index: index)
        annotations.append(.init(path: context.path, line: place.line, hunk: place.hunk, text: words))
        pendingLine = nil
        pendingText = ""
    }

    func removeAnnotation(at index: Int) {
        guard outcome == nil, !isSending, annotations.indices.contains(index) else { return }
        annotations.remove(at: index)
    }

    /// Binding another file would leave the notes without their file's provenance check.
    var keepsFile: String? {
        annotations.isEmpty ? nil : context?.path
    }

    func bind(_ context: CockpitGitReviewCommentContext) {
        guard outcome == nil, !isSending, keepsFile == nil || keepsFile == context.path else {
            notice = String(
                localized: "Anmerkungen gehören zu einer anderen Datei. Erst senden oder entfernen.", bundle: .main,
            )
            return
        }
        self.context = context
        notice = nil
    }

    func newComment() {
        guard !isSending, !isPreparing else { return }
        switch outcome {
        case .delivered?:
            outcome = nil; context = nil; intentID = UUID(); submittedText = nil; notice = nil
            annotations = []; pendingLine = nil; pendingText = ""
        case .failed?:
            // Not delivered: the draft keeps its line notes and their file for the next attempt, as the
            // failure text promises; only the attempt's identity is new.
            outcome = nil; intentID = UUID(); submittedText = nil; notice = nil
        default: break
        }
    }

    func send(
        validate: () async throws -> Void,
        deliver: (String, UUID) async -> UserInstructionOutcome,
    ) async {
        guard canSend, let context else { return }
        let text = draft.text
        let notes = annotations
        isSending = true
        defer { isSending = false }
        do {
            try await validate()
            try Task.checkCancellation()
            let result = try await deliver(
                context.payload(BoardDiffAnnotationComment.handback(note: text, annotations: notes)),
                intentID,
            )
            submittedText = text
            outcome = result
            if result == .delivered {
                clearSent(text)
            }
            if case let .failed(detail) = result {
                notice = detail
            }
        } catch {
            notice = "Nicht gesendet: \(error.localizedDescription) "
                + "Entwurf und ursprünglicher Kontext bleiben erhalten."
        }
    }

    func reconcile(_ state: UserInstructionState?) {
        guard let state, let outcome else { return }
        let receipt: UUID
        switch outcome {
        case let .waitingForFreeInput(id), let .awaitingAcceptance(id), let .deliveryUnclear(id, _): receipt = id
        default: return
        }
        switch state {
        case .waiting: self.outcome = .waitingForFreeInput(receipt: receipt)
        case .submitted: self.outcome = .awaitingAcceptance(receipt: receipt)
        case .unknown: self.outcome = .deliveryUnclear(
                receipt: receipt,
                detail: "Zustellung unklar; nicht erneut senden.",
            )
        case .delivered:
            self.outcome = .delivered
            clearSent(submittedText)
        case .dropped: self.outcome = .failed(detail: "Nicht zugestellt. Entwurf bleibt erhalten.")
        case .expired: self.outcome = .failed(
                detail: "Frist abgelaufen, weil die Session nicht startete. Nicht zugestellt; Entwurf bleibt erhalten.",
            )
        }
    }

    private func clearSent(_ text: String?) {
        if draft.text == text {
            draft.text = ""
        }
        annotations = []
    }
}
