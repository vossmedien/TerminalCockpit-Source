import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

/// Runs one batch: up to `maxConcurrent` tiles at once, the coordinator always alone. All transfer,
/// history and permission checks stay in `apply`. One tile's failure or cancellation never ends the
/// batch (16.11.2026, 092: one CancellationError left 43 leads "gestoppt"); only a cancelled batch
/// task, a revoked gate or a STOP does.
@MainActor
enum BulkRuntimeControlExecutor {
    typealias Subject = BulkRuntimeControlSubject
    typealias Receipt = BulkRuntimeControlReceipt

    static func run(
        subjects: [Subject], canContinue: @escaping @MainActor () -> Bool,
        userInitiated: Bool = false, maxConcurrent: Int = 1,
        began: @escaping @MainActor (Subject) -> Void = { _ in },
        apply: @escaping @MainActor (Subject) async throws -> Receipt,
        report: @escaping @MainActor (Receipt) -> Void,
    ) async -> [Receipt] {
        var results: [Int: Receipt] = [:]
        let width = max(1, maxConcurrent)
        await withTaskGroup(of: (Int, Receipt).self) { group in
            var running = 0, alone = false, stopped = false
            for (index, subject) in subjects.enumerated() {
                let solo = subject == .coordinator
                while running > 0, solo || alone || running >= width {
                    await settle(group.next(), into: &results, running: &running, alone: &alone, report: report)
                }
                if stopped || Task.isCancelled || !canContinue() {
                    stopped = true
                    let receipt = Receipt(subject: subject, outcome: .cancelled)
                    results[index] = receipt
                    report(receipt)
                    continue
                }
                began(subject)
                running += 1
                alone = solo
                // No `@MainActor in` here: Swift 6.4's region checker cannot check that form
                // ("Please file a bug"); `applyOne` is main-actor isolated and hops there itself.
                group.addTask {
                    let receipt = await applyOne(subject, userInitiated: userInitiated, apply: apply)
                    return (index, receipt)
                }
            }
            while running > 0 {
                await settle(group.next(), into: &results, running: &running, alone: &alone, report: report)
            }
        }
        return subjects.indices.compactMap { results[$0] }
    }

    private static func settle(
        _ finished: (Int, Receipt)?, into results: inout [Int: Receipt], running: inout Int, alone: inout Bool,
        report: @MainActor (Receipt) -> Void,
    ) {
        guard let (index, receipt) = finished else { return }
        results[index] = receipt
        running -= 1
        alone = false
        report(receipt)
    }

    private static func applyOne(
        _ subject: Subject, userInitiated: Bool, apply: @MainActor (Subject) async throws -> Receipt,
    ) async -> Receipt {
        let manual: SessionID? = if userInitiated, case let .session(id) = subject,
                                    CockpitResourceComposition.shared.manualStarts.insert(id).inserted {
            id
        } else {
            nil
        }
        defer {
            if let manual {
                CockpitResourceComposition.shared.manualStarts.remove(manual)
            }
        }
        do {
            return try await apply(subject)
        } catch is CancellationError {
            // Cancellation after entering the native path cannot prove that nothing changed. It ends
            // only this tile; the batch goes on unless its own task was cancelled.
            return .init(subject: subject, outcome: .unconfirmed("Wechsel abgebrochen; Ergebnis unklar."))
        } catch let failure as RuntimeControlResolver.Failure {
            return .init(subject: subject, outcome: .failed(failure.message))
        } catch {
            return .init(subject: subject, outcome: .failed(error.localizedDescription))
        }
    }
}
