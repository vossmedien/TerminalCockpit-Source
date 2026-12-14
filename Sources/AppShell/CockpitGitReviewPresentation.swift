import CoreDomain
import Foundation
import MacIntegration
import Observation
import ProjectFeature
import SwiftUI

/// Which running session uses a checkout. Integration writes into the target checkout, so a
/// checkout an agent works in is never a target (plan C04); the sheet names the occupant.
enum CockpitGitReviewPolicy {
    struct RunningCheckout: Equatable {
        let session: String
        let path: String
    }

    static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func occupant(of path: String, among running: [RunningCheckout]) -> String? {
        let target = normalized(path)
        return running.first { normalized($0.path) == target }?.session
    }
}

/// The one open "Arbeitsbäume und Review" sheet; the root view only presents it.
@MainActor
@Observable
final class CockpitGitReviewPresentation: Identifiable {
    let id = UUID()
    /// The window that asked for the review; only it presents the sheet.
    let windowID: UUID
    let controller: GitWorkspaceReviewController
    let canWrite: Bool
    let comment: CockpitGitReviewComment
    let recipient: CockpitSessionHistoryItem.Source
    private let checkout: String
    @ObservationIgnored private let running: @MainActor () -> [CockpitGitReviewPolicy.RunningCheckout]

    init(
        checkout: URL,
        windowID: UUID,
        canWrite: Bool,
        recipient: CockpitSessionHistoryItem.Source,
        running: @escaping @MainActor () -> [CockpitGitReviewPolicy.RunningCheckout],
    ) {
        self.windowID = windowID
        self.canWrite = canWrite
        self.recipient = recipient
        self.checkout = checkout.path
        comment = CockpitGitReviewComment.retained(for: recipient, checkout: checkout.path)
        self.running = running
        let gate = CockpitGitReviewGate()
        controller = GitWorkspaceReviewController(
            repository: checkout, source: checkout, executor: CockpitGitWorkspace.executor,
            authorize: { review in await gate.allows(target: review.target.directory.path) },
            receiptPersistence: LocalGitWorkspaceReviewReceiptStore(),
        )
        gate.presentation = self
    }

    func occupant(of path: String) -> String? {
        CockpitGitReviewPolicy.occupant(of: path, among: running())
    }

    func prepareComment(path: String?, goalCreatedAt: Int64?) async {
        guard canWrite, !comment.isPreparing, !comment.isSending, comment.outcome == nil,
              !controller.isLoading, !controller.isMutating,
              let path, let preview = controller.preview, let diff = controller.diff else { return }
        comment.isPreparing = true
        defer { comment.isPreparing = false }
        do {
            let context = try await CockpitGitReviewCommentContext.capture(
                preview: preview, path: path, displayedDiff: diff,
                recipient: recipient, checkout: checkout, goalCreatedAt: goalCreatedAt,
                executor: CockpitGitWorkspace.executor,
            )
            try Task.checkCancellation()
            comment.bind(context)
        } catch {
            comment.notice = "Kommentar nicht vorbereitet: \(error.localizedDescription) Entwurf bleibt erhalten."
        }
    }
}

/// Reads the sessions as they are right before Git writes, not as they were at opening.
@MainActor
private final class CockpitGitReviewGate {
    weak var presentation: CockpitGitReviewPresentation?

    func allows(target path: String) -> Bool {
        guard let presentation, presentation.canWrite else { return false }
        return presentation.occupant(of: path) == nil
    }
}

/// The review a window asked for. Kept outside the root view's state; each window presents only
/// its own request.
@MainActor
@Observable
final class CockpitGitReviewPresenter {
    static let shared = CockpitGitReviewPresenter()
    var current: CockpitGitReviewPresentation?
}

extension CockpitRootView {
    func requestGitReview(for session: WorkspaceSession) {
        CockpitGitReviewPresenter.shared.current = CockpitGitReviewPresentation(
            checkout: URL(fileURLWithPath: session.path),
            windowID: currentWindowID,
            canWrite: isPrimaryWindow,
            recipient: historySource(session),
            running: runningCheckouts,
        )
    }

    var gitReviewPresentation: Binding<CockpitGitReviewPresentation?> {
        let presenter = CockpitGitReviewPresenter.shared
        let window = currentWindowID
        let current = presenter.current.flatMap { $0.windowID == window ? $0 : nil }
        return Binding(
            get: { current },
            set: {
                if $0 == nil, presenter.current?.windowID == window {
                    presenter.current = nil
                }
            },
        )
    }

    func gitReviewSheet(_ presentation: CockpitGitReviewPresentation) -> some View {
        GitWorkspaceReviewSheet(
            controller: presentation.controller,
            canWrite: presentation.canWrite,
            ownerDescription: { path in
                presentation.occupant(of: path).map {
                    String(localized: "Von laufender Session „\($0)“ verwendet", bundle: .main)
                }
            },
            importWorktree: nil,
            comment: { path in gitReviewComment(presentation, path: path) },
            pickedLine: presentation.comment.pendingLine,
            pickLine: { presentation.comment.pendingLine = $0 },
        )
    }

    private func gitReviewComment(_ presentation: CockpitGitReviewPresentation, path: String?) -> some View {
        GitWorkspaceReviewCommentSection(
            comment: presentation.comment,
            recipient: "\(presentation.recipient.session) · \(presentation.recipient.project)",
            canPrepare: presentation.canWrite && path != nil && presentation.controller.diff != nil,
            prepare: {
                await presentation.prepareComment(
                    path: path, goalCreatedAt: gitReviewGoalCreatedAt(presentation.recipient),
                )
            },
            send: {
                let notes = presentation.comment.annotations
                await presentation.comment.send(
                    validate: {
                        guard let context = presentation.comment.context else { throw CancellationError() }
                        try await validateGitComment(context)
                    },
                    deliver: { text, id in
                        guard let context = presentation.comment.context else {
                            return .failed(detail: String(localized: "Kein gebundener Git-Kontext.", bundle: .main))
                        }
                        return await sendGitComment(text, id: id, context: context)
                    },
                )
                var accepted = presentation.comment.outcome != nil
                if case .failed? = presentation.comment.outcome {
                    accepted = false
                }
                if accepted, let failure = await postDiffAnnotationsToIssue(
                    notes, sessionID: presentation.recipient.sessionID.rawValue.uuidString,
                ) {
                    presentation.comment.notice = failure
                }
            },
            state: instructionState,
            diff: presentation.controller.diff,
        )
    }

    private func runningCheckouts() -> [CockpitGitReviewPolicy.RunningCheckout] {
        workspaceSessions
            .filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
            .map { .init(session: $0.session, path: $0.path) }
    }
}

extension CockpitRootView {
    func gitReviewGoalCreatedAt(_ source: CockpitSessionHistoryItem.Source) -> Int64? {
        orchestration?.liveSnapshots.values.first {
            $0.identity.sessionID == source.sessionID && $0.identity.accountID == source.accountID
                && $0.identity.threadID == source.threadID
        }?.nativeGoalCreatedAt
    }

    func validateGitComment(_ context: CockpitGitReviewCommentContext) async throws {
        guard let session = currentHistorySession(context.recipient),
              context.matches(session, goalCreatedAt: gitReviewGoalCreatedAt(context.recipient)) else {
            throw CockpitGitReviewCommentError.recipientChanged
        }
        try await context.validate(executor: CockpitGitWorkspace.executor)
        try Task.checkCancellation()
        guard let current = currentHistorySession(context.recipient),
              context.matches(current, goalCreatedAt: gitReviewGoalCreatedAt(context.recipient)) else {
            throw CockpitGitReviewCommentError.recipientChanged
        }
    }

    func sendGitComment(_ text: String, id: UUID, context: CockpitGitReviewCommentContext) async
        -> UserInstructionOutcome {
        configureNativeInstructionAuthorization(namespace: CockpitGitReviewComment.scope) { receipt in
            guard let comment = CockpitGitReviewComment.pending(receipt), let context = comment.context else {
                return .wait("Der ursprüngliche Git-Kommentarkontext ist nicht verbunden; nichts wird erneut gesendet.")
            }
            do {
                try await validateGitComment(context)
                return .ready
            } catch {
                return .reject("Gitstand oder Originalempfänger geändert: \(error.localizedDescription)")
            }
        }
        guard isPrimaryWindow, let current = currentHistorySession(context.recipient),
              runtimeStore.runtime(for: current.id)?.lifecycle.isRunning == true else {
            return .failed(detail: "Die ursprüngliche Session ist nicht für Eingabe verbunden.")
        }
        let receipt = await makeNativeInstructionReceipt(
            intentID: id.uuidString, payloadIdentity: CockpitGitReviewComment.scope, text: text, into: current,
            authorizationID: id.uuidString, authorizationScope: CockpitGitReviewComment.scope,
        )
        do {
            try await validateGitComment(context)
            try Task.checkCancellation()
            return await .init(receipt: enqueueNativeInstruction(receipt, text: text, sender: .user))
        } catch {
            return .failed(detail: "Nicht gesendet: \(error.localizedDescription) Entwurf bleibt erhalten.")
        }
    }
}
