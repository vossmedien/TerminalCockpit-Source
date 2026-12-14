import CoreDomain
import Foundation
import PerformanceSupport
import TerminalHostProtocol

/// The measured inputs of the worker bound (SPAR-AC-6, K1). Memory and pressure come from the host
/// admission status the app already observes; disk from the project's own volume. A missing value
/// stays nil and is named in the receipt, never filled with a guess.
@MainActor
enum CockpitCapacityMeasurement {
    /// One app-lifetime sampler for the case where no host admission status is available yet.
    private static let memorySampler = HostMemorySignals()

    static func measurement(workingDirectory: String?, occupiedWriters: Int) -> HostResourceMeasurement {
        let resources = CockpitResourceComposition.shared.hostStatus?.resources
        let measured = resources?.availableMemoryBytes == nil ? memorySampler.refreshedSnapshot() : nil
        return HostResourceMeasurement(
            capturedAt: Date(),
            availableMemoryBytes: resources?.availableMemoryBytes ?? measured?.availableMemoryBytes,
            pressure: resources?.pressure.rawValue ?? measured?.pressure.rawValue,
            freeDiskBytes: workingDirectory.flatMap(freeDiskBytes(atPath:)),
            providerRemainingDelegations: nil,
            occupiedWriters: occupiedWriters,
        )
    }

    /// Important-usage capacity: what macOS will still hand out, not the nominal free space.
    static func freeDiskBytes(atPath path: String) -> UInt64? {
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage, capacity > 0
        else { return nil }
        return UInt64(capacity)
    }
}

/// Why the saving mode refused one more writing worker: the measured bound, never a fixed number.
struct CockpitWorkerCapacityBound: LocalizedError, Equatable {
    let budget: WorkerCapacityBudget
    let occupied: Int

    var errorDescription: String? {
        String(
            localized: """
            Spar-Modus: \(occupied) schreibende Worker belegt, gemessene Obergrenze \(budget.concurrentWriters) \
            (\(budget.boundedBy.joined(separator: ", "))). Teilauftrag zurückstellen oder warten, bis ein \
            Vorgänger abgenommen ist.
            """, bundle: .main,
        )
    }
}

extension CockpitRootView {
    /// The saving mode's measured bound; the everyday mode keeps its unlimited behaviour (K1).
    func requireMeasuredWorkerCapacity(workingDirectory: String?, occupied: Int) throws {
        let measurement = CockpitCapacityMeasurement.measurement(
            workingDirectory: workingDirectory, occupiedWriters: occupied,
        )
        let (budget, admitted) = WorkerCapacityRule.admits(measurement)
        guard admitted else { throw CockpitWorkerCapacityBound(budget: budget, occupied: occupied) }
        CockpitOrchestrationLog.logger.notice("spar-modus Kapazität: \(budget.note, privacy: .public)")
    }
}
