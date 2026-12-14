import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Tracks batch request IDs submitted by the local Mac user in memory so `attemptInboxAnswer`
/// admits them without widening file-based permissions for external processes (TC#233).
@MainActor
final class CockpitInboxBatchReceipts {
    static let shared = CockpitInboxBatchReceipts()
    nonisolated static let caller = "app:inbox-batch"
    private var localIDs: [String] = []
    private var lookup: Set<String> = []

    func register(_ ids: [String]) {
        for id in ids where lookup.insert(id).inserted {
            localIDs.append(id)
        }
        if localIDs.count > 512 {
            let overflow = localIDs.count - 512
            localIDs.prefix(overflow).forEach { lookup.remove($0) }
            localIDs.removeFirst(overflow)
        }
    }

    func isLocal(_ requestID: String) -> Bool {
        lookup.contains(requestID)
    }
}

/// One line's live receipt row in `CockpitInboxBatchAnswerBar` (TC#233).
struct CockpitInboxBatchRow: Identifiable, Equatable {
    enum State: Equatable { case waiting, done, failed(String) }

    let id: String
    let shortID, answer, requestID: String?
    var state: State

    init(id: String, shortID: String?, answer: String?, requestID: String? = nil, state: State) {
        (self.id, self.shortID, self.answer, self.requestID, self.state) = (id, shortID, answer, requestID, state)
    }

    init(index: Int, item: InboxBatchAnswerItem) {
        (id, shortID, answer, requestID) = (
            item.requestID ?? "\(index)-\(item.line)", item.shortID ?? item.line, item.answer, item.requestID,
        )
        let queued = item.status == .queued
        state = Self.state(
            for: queued ? item.phase : .failed,
            detail: item.detail,
            fallback: queued ? "Antwort nicht zugestellt." : "Ungültige Zeile.",
        )
    }

    mutating func apply(_ receipt: InboxActionReceipt) {
        state = Self.state(for: receipt.phase, detail: receipt.detail, fallback: "Antwort nicht zugestellt.")
    }

    private static func state(for phase: InboxActionReceipt.Phase?, detail: String?, fallback: String) -> State {
        switch phase {
        case .done: .done
        case .failed, .unknown: .failed(detail ?? fallback)
        case .queued, nil: .waiting
        }
    }
}

/// Compact Signal bar to answer multiple open questions in one line (`Q33 ja, Q35 A, Q39 2`; TC#233).
struct CockpitInboxBatchAnswerBar: View {
    let submit: @MainActor (String) async -> InboxBatchAnswerResult
    var desk = InboxDecisionDesk(inbox: .standard)
    var width: CGFloat? = CockpitNoticeLayout.width
    /// Allows deterministic rendering of the focused outline in QA snapshots without window focus.
    var showsFocusRing = false

    @State private var text: String
    @State private var rows: [CockpitInboxBatchRow]
    @State private var isSubmitting: Bool
    @FocusState private var isFocused: Bool

    init(
        desk: InboxDecisionDesk = InboxDecisionDesk(inbox: .standard),
        width: CGFloat? = CockpitNoticeLayout.width,
        initialText: String = "",
        initialRows: [CockpitInboxBatchRow] = [],
        initialSubmitting: Bool = false,
        showsFocusRing: Bool = false,
        submit: @escaping @MainActor (String) async -> InboxBatchAnswerResult,
    ) {
        (self.desk, self.width, self.showsFocusRing, self.submit) = (desk, width, showsFocusRing, submit)
        _text = State(initialValue: initialText)
        _rows = State(initialValue: initialRows)
        _isSubmitting = State(initialValue: initialSubmitting)
    }

    private var canSend: Bool {
        !isSubmitting && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var pendingIDs: [String] {
        rows.compactMap { $0.state == .waiting ? $0.requestID : nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Text(verbatim: "Sammelantwort · Komma getrennt")
                .font(.caption.weight(.medium)).foregroundStyle(CockpitSignal.secondary)
            inputRow
            if isSubmitting {
                Text(verbatim: "Antworten werden zugestellt …")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(rows) { rowView($0) }
                }
            }
        }
        .foregroundStyle(CockpitSignal.paper)
        .cockpitSignalCard(padding: CockpitSpacing.medium)
        .frame(width: width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Sammelantwort für Rückfragen"))
        .task(id: pendingIDs) { await pollPendingReceipts(pendingIDs) }
    }

    private var inputRow: some View {
        HStack(alignment: .center, spacing: 8) {
            TextField(text: $text, prompt: Text(verbatim: "Q33 ja, Q35 A, Q39 2"), axis: .vertical) {
                Text(verbatim: "Sammelantwort")
            }
            .textFieldStyle(.plain)
            .font(.system(.callout, design: .monospaced).monospacedDigit())
            .lineLimit(1 ... 3)
            .disabled(isSubmitting)
            .focused($isFocused)
            .onSubmit {
                if canSend {
                    triggerSubmit()
                }
            }
            Button(action: triggerSubmit) {
                Group {
                    if isSubmitting {
                        ProgressView().scaleEffect(0.5).frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "arrow.up").font(.callout.weight(.bold))
                    }
                }
                .frame(minWidth: 16)
            }
            .buttonStyle(CockpitSignalActionButtonStyle())
            .disabled(!canSend)
            .help(Text(verbatim: "Sammelantwort senden"))
            .accessibilityLabel(Text(verbatim: "Sammelantwort senden"))
        }
        .padding(.leading, 10).padding(.trailing, 5).padding(.vertical, 5)
        .background(
            CockpitSignal.surfaceRaised,
            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
        )
        .overlay {
            if isFocused || showsFocusRing {
                RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
                    .strokeBorder(CockpitSignal.action.opacity(0.6), lineWidth: 1.5)
            } else {
                CockpitSignalOutline(radius: CockpitSignal.rowRadius)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: isFocused)
    }

    private func rowView(_ row: CockpitInboxBatchRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let shortID = row.shortID {
                Text(verbatim: shortID)
                    .font(.system(.caption, design: .monospaced).monospacedDigit().weight(.semibold))
                    .foregroundStyle(CockpitSignal.secondary)
                    .frame(minWidth: 48, alignment: .leading)
            }
            Text(verbatim: "·").font(.caption).foregroundStyle(CockpitSignal.secondary)
            switch row.state {
            case .done:
                Text(verbatim: row.answer ?? "").font(.caption).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                Spacer(minLength: 4)
                statusPill("done", fill: CockpitSignal.done)
            case .waiting:
                Text(verbatim: row.answer ?? "").font(.caption).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                Spacer(minLength: 4)
                statusPill("wartet", fill: CockpitSignal.working)
            case let .failed(reason):
                Text(verbatim: reason)
                    .font(.caption).foregroundStyle(CockpitSignal.actionText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }

    private func statusPill(_ label: String, fill: Color) -> some View {
        Text(verbatim: label)
            .font(.caption2.weight(.bold))
            .foregroundStyle(CockpitSignal.onColor)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(Capsule().fill(fill))
    }

    private func triggerSubmit() {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !isSubmitting else { return }
        isSubmitting = true
        Task {
            let result = await submit(raw)
            rows = result.items.enumerated().map { CockpitInboxBatchRow(index: $0.offset, item: $0.element) }
            if result.acceptedCount > 0, result.rejectedCount == 0,
               text.trimmingCharacters(in: .whitespacesAndNewlines) == raw {
                text = ""
            }
            isSubmitting = false
        }
    }

    private func pollPendingReceipts(_ ids: [String]) async {
        guard !ids.isEmpty else { return }
        let targetDesk = desk
        var remaining = 150
        // Abfrageschleife: liest Quittungsstand offener Sammelantwort-Zeilen alle 400 ms, höchstens 60 s (150 Ticks).
        while !Task.isCancelled, remaining > 0 {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let fetched = await Task.detached(priority: .utility) {
                ids.compactMap { id in (try? targetDesk.status(id: id)).map { (id, $0) } }
            }.value
            for (id, receipt) in fetched {
                if let index = rows.firstIndex(where: { $0.requestID == id }) {
                    rows[index].apply(receipt)
                }
            }
            if !rows.contains(where: { $0.state == .waiting }) {
                return
            }
            remaining -= 1
        }
    }
}

@MainActor
extension CockpitInboxBatchAnswerBar {
    /// Submits a Mac UI batch answer line (`Q33 ja, Q35 A, Q39 2`; TC#233) via `InboxDecisionDesk`,
    /// pre-registering local request IDs before disk write and waking the inbox action loop.
    static func submitLocally(
        _ raw: String, desk: InboxDecisionDesk = InboxDecisionDesk(inbox: .standard),
    ) async -> InboxBatchAnswerResult {
        let batchID = UUID().uuidString.lowercased()
        // Pre-register deterministic line IDs on MainActor before disk write so runInboxActions() cannot race.
        let plannedIDs = InboxBatchAnswer.parse(raw).enumerated().map {
            InboxBatchAnswer.lineRequestID(batchRequestID: batchID, index: $0.offset, shortID: $0.element.shortID)
        }
        CockpitInboxBatchReceipts.shared.register(plannedIDs)
        let submitted: Result<InboxBatchAnswerResult?, Error> = await Task.detached(priority: .utility) {
            Result {
                try desk.submitBatch(
                    requestID: batchID, answers: raw, caller: CockpitInboxBatchReceipts.caller, allows: { _ in true },
                )
            }
        }.value
        switch submitted {
        case let .success(result?):
            CockpitInboxWake.shared.signal()
            return result
        case .success(nil):
            CockpitInboxWake.shared.signal()
            let msg = "Noch keine offenen Rückfragen veröffentlicht – kurz warten und erneut senden."
            return InboxBatchAnswerResult(items: [.init(line: raw, shortID: nil, status: .rejected, detail: msg)])
        case let .failure(error):
            let msg = error.localizedDescription
            return InboxBatchAnswerResult(items: [.init(line: raw, shortID: nil, status: .rejected, detail: msg)])
        }
    }
}

extension CockpitRootView {
    /// Mirrors every safety guard of `tileDialogQuestion(for:)`, omitting only the external-agent setting check
    /// because the local Mac user submitted this batch line in-process (`CockpitInboxBatchReceipts`).
    func localTileBatchQuestion(for request: InboxActionRequest) -> CockpitQuestion? {
        let text = request.text ?? ""
        guard let key = CockpitInboxTileDialog.questionKey(request.eventID),
              let question = questionCenter.shownOrSnoozed.first(where: { $0.id == key }), question.takesInboxChoice,
              !question.answerOptions.isEmpty || question.takesInboxText, !questionCenter.wasAnswered(question),
              question.route == .goalWait || openDialogSummary(question.sessionID) == nil,
              question.route == .goalWait || question.answerOptions.contains(text)
              || question.takesInboxText && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              question.route == .goalWait
              || !question.askedAgain(after: request.createdAt, userTurnAt(question.sessionID)),
              !answerLocked(question)
        else { return nil }
        return question
    }
}
