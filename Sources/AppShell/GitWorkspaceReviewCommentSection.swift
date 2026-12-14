import DesignSystem
import Foundation
import SwiftUI

/// The review comment entry: binds a draft to the shown Git revision and its original recipient.
/// Sending, validation and delivery stay with `CockpitGitReviewComment` and the native journal.
struct GitWorkspaceReviewCommentSection: View {
    let comment: CockpitGitReviewComment
    let recipient: String
    let canPrepare: Bool
    let prepare: () async -> Void
    let send: () async -> Void
    let state: (UUID) -> UserInstructionState?
    /// The diff the context is bound to; line notes are only accepted against exactly this text.
    var diff: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Prüfkommentar an \(recipient)", bundle: .main))
                .font(.callout.weight(.semibold))
            VStack(alignment: .leading, spacing: 6) {
                if let context = comment.context {
                    Text(binding(context)).font(.caption).foregroundStyle(CockpitSignal.secondary)
                        .textSelection(.enabled)
                    annotationEditor
                    TextEditor(text: Bindable(comment.draft).text)
                        .font(.callout).frame(minHeight: 54, maxHeight: 90).cockpitSignalTextField()
                        .disabled(comment.outcome != nil || comment.isSending)
                        .accessibilityLabel(String(localized: "Prüfkommentar", bundle: .main))
                } else {
                    Text(String(
                        localized: "Eine Datei mit Diff auswählen und den Kommentar an diesen Stand binden.",
                        bundle: .main,
                    )).font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
                if let line = outcomeLine ?? comment.notice {
                    Text(line).font(.caption).textSelection(.enabled)
                }
                controls
            }
        }
        .padding(CockpitSpacing.medium).frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
        .onChange(of: receiptState, initial: true) { comment.reconcile(receiptState) }
    }

    @ViewBuilder private var annotationEditor: some View {
        ForEach(Array(comment.annotations.enumerated()), id: \.offset) { index, note in
            HStack {
                Text("\(note.location): \(note.text)").font(.caption).lineLimit(2)
                Spacer()
                Button(String(localized: "Anmerkung entfernen", bundle: .main), systemImage: "minus.circle") {
                    comment.removeAnnotation(at: index)
                }
                .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle()).disabled(comment.outcome != nil)
                .help(String(localized: "Anmerkung entfernen", bundle: .main))
            }
        }
        if comment.outcome == nil {
            HStack {
                Text(comment.pendingLine.map { String(localized: "Diff-Zeile \($0 + 1)", bundle: .main) }
                    ?? String(localized: "Zeile im Diff anklicken", bundle: .main))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
                TextField(String(localized: "Anmerkung zur Zeile", bundle: .main), text: Bindable(comment).pendingText)
                    .textFieldStyle(.roundedBorder)
                Button(String(localized: "Anmerken", bundle: .main)) {
                    if let diff {
                        comment.addPendingAnnotation(diff: diff)
                    }
                }
                .disabled(comment.pendingLine == nil || diff == nil
                    || comment.pendingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
        }
    }

    private var controls: some View {
        HStack(spacing: CockpitSpacing.small) {
            if comment.context == nil || comment.outcome == nil {
                Button(String(localized: "An diesen Stand binden", bundle: .main)) { Task { await prepare() } }
                    .disabled(!canPrepare || comment.isPreparing || comment.isSending)
            }
            if comment.isPreparing || comment.isSending {
                ProgressView()
            }
            Spacer()
            if comment.outcome != nil {
                Button(String(localized: "Neuer Kommentar", bundle: .main)) { comment.newComment() }
                    .disabled(!canStartNew)
            } else if comment.context != nil {
                Button(String(localized: "An Originalagent senden", bundle: .main)) { Task { await send() } }
                    .disabled(!comment.canSend)
            }
        }
        .buttonStyle(CockpitSignalCapsuleButtonStyle())
    }

    private var receiptState: UserInstructionState? {
        switch comment.outcome {
        case let .waitingForFreeInput(id)?, let .awaitingAcceptance(id)?, let .deliveryUnclear(id, _)?: state(id)
        default: nil
        }
    }

    private var canStartNew: Bool {
        switch comment.outcome {
        case .delivered?, .failed?: true
        default: false
        }
    }

    private var outcomeLine: String? {
        switch comment.outcome {
        case .delivered?:
            String(localized: "Native Annahme bestätigt; das ist keine Prüfung oder Freigabe.", bundle: .main)
        case .waitingForFreeInput?: UserInstructionOutcome.waitingDetail
        case .awaitingAcceptance?: UserInstructionOutcome.acceptanceDetail
        case let .deliveryUnclear(_, detail)?, let .failed(detail)?: detail
        case nil: nil
        }
    }

    private func binding(_ context: CockpitGitReviewCommentContext) -> String {
        let source = String(context.review.sourceHead.prefix(10))
        let target = String(context.review.targetHead.prefix(10))
        return String(
            localized: "Gebunden an \(context.path) · Quelle \(source) → Ziel \(target) · \(context.diffMode)",
            bundle: .main,
        )
    }
}
