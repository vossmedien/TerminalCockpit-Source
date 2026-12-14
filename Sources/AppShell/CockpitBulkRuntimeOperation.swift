import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation

/// Every batch registers here from its start to its end, however it was started (sheet, helper,
/// `cockpit_runtime_switch`). A cancel skips each tile not yet begun; a tile already switching
/// finishes on its own path. Before TC#152 only an app restart ended a running batch (317 tiles).
@MainActor
@Observable
final class BulkRuntimeCancellation {
    static let shared = BulkRuntimeCancellation()

    private var batches: [UUID: Bool] = [:]

    var isRunning: Bool {
        batches.values.contains(false)
    }

    /// An automatic batch (limit switch, group failover) is not the user's to cancel: it is not
    /// registered, so `cancelAll` and the sheet's button never reach it.
    func begin(cancellable: Bool = true) -> UUID {
        let id = UUID()
        if cancellable {
            batches[id] = false
        }
        return id
    }

    func end(_ id: UUID) {
        batches[id] = nil
    }

    func isCancelled(_ id: UUID) -> Bool {
        batches[id] == true
    }

    /// The number of batches this call ended; batches started afterwards are not affected.
    @discardableResult
    func cancelAll() -> Int {
        let open = batches.filter { !$0.value }.keys
        open.forEach { batches[$0] = true }
        return open.count
    }

    /// The receipt of a `cancel` request (`cockpit_runtime_switch`, helper `--cancel on`); nil for any other.
    func result(of request: RuntimeSwitchRequest) -> RuntimeSwitchResult? {
        guard request.cancel == true else { return nil }
        let ended = cancelAll()
        let line = ended == 0 ? String(localized: "Kein Sammelwechsel lief; nichts abgebrochen.", bundle: .main)
            : String(
                localized: "Sammelwechsel abgebrochen; begonnene Kacheln enden auf ihrem Pfad, die übrigen bleiben.",
                bundle: .main,
            )
        return .init(requestID: request.id, applied: ended, total: ended, lines: [line])
    }
}

extension CockpitRootView {
    /// `alle` switches the coordinator first, so a cancel or restart during the tiles cannot leave it
    /// behind (TC#152). The request is registered from its start: a cancel while the coordinator waits
    /// for another batch or switches also skips every tile; a coordinator switch already begun finishes.
    func coordinatorFirstRuntimeSwitch(
        _ request: RuntimeSwitchRequest, coordinator includesCoordinator: Bool, tiles: Int,
        admitted: @escaping @MainActor @Sendable () throws -> Void,
        switchTiles: () async -> ([BulkRuntimeControlReceipt], [String]),
    ) async -> RuntimeSwitchResult {
        let cancellation = BulkRuntimeCancellation.shared, batch = cancellation.begin()
        defer { cancellation.end(batch) }
        var coordinator: (line: String, changed: Bool)?
        if includesCoordinator {
            coordinator = await runtimeSwitchSlotsFree(
                [CockpitRuntimeSwitchQueue.coordinatorSlot], coordinatorPause: true, unlessCancelled: batch,
            ) ? queuedCoordinatorSwitch(request, admitted: admitted)
                : (String(localized: "Koordinator: nicht ausgeführt (abgebrochen).", bundle: .main), false)
        }
        let (receipts, lines) = cancellation.isCancelled(batch)
            ? ([], [String(localized: "\(tiles) Kacheln nicht ausgeführt (abgebrochen).", bundle: .main)])
            : await switchTiles()
        let applied = receipts.filter { $0.outcome == .applied }.count + (coordinator?.changed == true ? 1 : 0)
        return .init(
            requestID: request.id, applied: applied, total: tiles + (coordinator == nil ? 0 : 1),
            lines: [coordinator?.line].compactMap(\.self) + lines,
        )
    }

    /// Waits like `CockpitRuntimeSwitchQueue.acquire`/`acquireCoordinator` until `ids` are free, but
    /// ends at a cancel of `batch`; the caller then acquires them without a further wait.
    func runtimeSwitchSlotsFree(
        _ ids: Set<SessionID>, coordinatorPause: Bool = false, unlessCancelled batch: UUID,
        waiting: (Set<SessionID>) -> Void = { _ in },
    ) async -> Bool {
        var polls = 0
        while (coordinatorPause && CockpitBulkCoordinatorPause.holders > 0) || CockpitRuntimeSwitchQueue.overlaps(ids) {
            if polls % 120 == 0 {
                waiting(CockpitRuntimeSwitchQueue.busy.intersection(ids))
            }
            polls += 1
            guard !BulkRuntimeCancellation.shared.isCancelled(batch),
                  await (try? Task.sleep(for: CockpitRuntimeSwitchQueue.pollInterval)) != nil else { return false }
        }
        return !BulkRuntimeCancellation.shared.isCancelled(batch)
    }

    var bulkRuntimeOperation: BulkRuntimeOperationController {
        .shared
    }

    func startBulkRuntimeOperation(_ ids: [SessionID], changes: BulkRuntimeControlRequest) {
        let operation = bulkRuntimeOperation
        let subjects = BulkRuntimeControlScope.subjects(ids, includesCoordinator: changes.includesCoordinator)
        let names = Dictionary(uniqueKeysWithValues: subjects.map { ($0, bulkSubjectName($0)) })
        operation.start(total: subjects.count, operation: { progress in
            await switchSessions(ids, changes: changes, userInitiated: true, began: {
                progress.began($0, name: names[$0] ?? bulkSubjectName($0))
            }, report: { receipt in
                let line = bulkReceiptText(receipt)
                progress.received(receipt, text: line)
                postBulkRuntimeResult(
                    receipt,
                    name: names[receipt.subject] ?? bulkSubjectName(receipt.subject),
                    line: line,
                )
            })
        }, completed: {
            let summary = operation.completionSummary + " Ergebnisse in der Sessionsteuerung."
            projectNotice = .init(title: "Sammelwechsel abgeschlossen", message: summary)
            CockpitSessionNotices.post(
                .init(kind: .runtimeSwitch, title: "Sammelwechsel abgeschlossen", body: summary),
                sessionID: nil,
            )
        })
    }

    func bulkSubjectName(_ subject: BulkRuntimeControlSubject) -> String {
        switch subject {
        case let .session(id):
            workspaceSessions.first { $0.id == id }.map { "\($0.project) · \($0.session)" } ?? id.rawValue.uuidString
        case .coordinator: "Koordinator"
        }
    }

    private func postBulkRuntimeResult(_ receipt: BulkRuntimeControlReceipt, name: String, line: String) {
        let title = switch receipt.outcome {
        case .applied: "Session \(name) erfolgreich umgestellt"
        case .unchanged: "Session \(name) unverändert"
        case .failed: "Session \(name): Wechsel fehlgeschlagen"
        case .unconfirmed: "Session \(name): Ergebnis unbestätigt"
        case .cancelled: "Session \(name): Wechsel nicht ausgeführt"
        }
        projectNotice = .init(title: title, message: line)
        let id: SessionID? = if case let .session(id) = receipt.subject {
            id
        } else {
            nil
        }
        CockpitSessionNotices.post(.init(kind: .runtimeSwitch, title: title, body: line), sessionID: id)
    }
}
