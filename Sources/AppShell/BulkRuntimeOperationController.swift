import CoreDomain
import Foundation
import Observation

/// Owns the manual operation independently of the sheet that presents its progress.
@MainActor
@Observable
final class BulkRuntimeOperationController {
    static let shared = BulkRuntimeOperationController()

    struct Result: Identifiable {
        let receipt: BulkRuntimeControlReceipt
        let text: String
        var id: BulkRuntimeControlSubject {
            receipt.subject
        }
    }

    private(set) var isRunning = false
    private(set) var total = 0
    private(set) var current: BulkRuntimeControlSubject?
    private(set) var currentName: String?
    private(set) var results: [Result] = []
    @ObservationIgnored private var task: Task<Void, Never>?

    var hasActivity: Bool {
        isRunning || !results.isEmpty
    }

    var summary: String {
        "\(results.count) von \(total) bearbeitet"
    }

    var completionSummary: String {
        let applied = results.filter { $0.receipt.outcome == .applied }.count
        let unchanged = results.filter { $0.receipt.outcome == .unchanged }.count
        let other = results.count - applied - unchanged
        return "\(applied) umgestellt, \(unchanged) unverändert, \(other) nicht bestätigt."
    }

    @discardableResult
    func start(
        total: Int,
        operation: @escaping @MainActor (BulkRuntimeOperationController) async -> Void,
        completed: @escaping @MainActor () -> Void = {},
    ) -> Bool {
        guard !isRunning, total > 0 else { return false }
        self.total = total
        results = []
        current = nil
        currentName = nil
        isRunning = true
        task = Task { @MainActor in
            await operation(self)
            current = nil
            currentName = nil
            isRunning = false
            task = nil
            completed()
        }
        return true
    }

    func began(_ subject: BulkRuntimeControlSubject, name: String) {
        current = subject
        currentName = name
    }

    func received(_ receipt: BulkRuntimeControlReceipt, text: String) {
        guard !results.contains(where: { $0.id == receipt.subject }) else { return }
        results.append(.init(receipt: receipt, text: text))
        current = nil
        currentName = nil
    }

    func cancel() {
        task?.cancel()
    }

    func waitForCompletion() async {
        await task?.value
    }
}
