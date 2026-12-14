import Foundation
import Observation
import PerformanceSupport

/// Names come from the existing workspace. Process/protocol collection stays in the injected reader.
public struct CockpitResourceLabels: Sendable {
    public let owners: [String: String]
    public let projects: [String: String]
    public let sources: [String: String]

    public init(owners: [String: String], projects: [String: String], sources: [String: String]) {
        self.owners = owners
        self.projects = projects
        self.sources = sources
    }
}

@MainActor
@Observable
public final class CockpitResourceController {
    public private(set) var measurement: ProcessResourceMeasurement?
    public private(set) var labels: CockpitResourceLabels?
    public private(set) var isMeasuring = false
    public private(set) var notice: String?
    @ObservationIgnored private let reader: ProcessResourceMeasurementReader
    @ObservationIgnored private let readLabels: @MainActor () -> CockpitResourceLabels
    @ObservationIgnored private var generation = 0
    @ObservationIgnored var controlRows: @MainActor () -> [CockpitResourceControlRow] = { [] }

    public init(
        reader: ProcessResourceMeasurementReader,
        labels: @escaping @MainActor () -> CockpitResourceLabels,
    ) {
        self.reader = reader
        readLabels = labels
    }

    public func refresh() async {
        guard !isMeasuring else { return }
        let current = generation
        isMeasuring = true
        measurement = nil
        notice = nil
        defer {
            isMeasuring = false
        }
        do {
            await CockpitResourceComposition.shared.refreshHostResources()
            let result = try await reader.read()
            guard generation == current, !Task.isCancelled else { return }
            labels = readLabels()
            measurement = result
        } catch is CancellationError {
            // Dismissal or cancellation must not publish an older measurement.
        } catch ProcessResourceMeasurementError.bindingsChanged {
            guard generation == current else { return }
            notice = String(localized: "Zuordnung geändert. Bitte erneut messen.", bundle: .main)
        } catch {
            guard generation == current else { return }
            // Do not publish raw process/adapter errors or private endpoint information.
            notice = String(localized: "Ressourcenmessung derzeit nicht verfügbar.", bundle: .main)
        }
    }

    /// Call when closing the view or when the composition observes a workspace/runtime change.
    public func invalidate() {
        generation += 1
        measurement = nil
        labels = nil
        notice = String(localized: "Zuordnung geändert. Bitte erneut messen.", bundle: .main)
        // Keep the active-read lease until its await returns; invalidation must not start a second sampler.
    }
}
