import Foundation

public enum ProcessResourceMeasurementError: Error, Equatable {
    case invalidObservation
    case bindingsChanged
}

public struct ProcessResourceMeasurement: Sendable {
    public let observation: ProcessResourceObservation
    public let inventory: ProcessResourceInventory

    public var unobservedOwnerIDs: Set<String> {
        let bound = observation.bindings.filter { $0.expectedStart != nil }
            .reduce(into: Set<String>()) { $0.formUnion($1.ownerIDs) }
        let measured = inventory.processes.filter { $0.metrics != nil }
            .reduce(into: Set<String>()) { $0.formUnion($1.ownerIDs) }
        return Set(observation.owners.map(\.id)).subtracting(bound.intersection(measured))
    }

    public var isComplete: Bool {
        inventory.isComplete && unobservedOwnerIDs.isEmpty && observation.sources.allSatisfy {
            $0.state == .available || $0.state == .absent
        }
    }

    public func knownSharedMetrics() throws -> ProcessResourceMetrics {
        try ProcessResourceProjection.sum(inventory.processes.filter(\.isShared))
    }

    public func knownUnassignedMetrics() throws -> ProcessResourceMetrics {
        try ProcessResourceProjection.sum(inventory.processes.filter(\.ownerIDs.isEmpty))
    }
}

/// One native sample bracketed by two read-only binding observations; no timer or mutation.
public struct ProcessResourceMeasurementReader: Sendable {
    public typealias Observe = @Sendable () async throws -> ProcessResourceObservation
    public typealias Sample = @Sendable (
        [ProcessResourceRoot], [ProcessResourceOwner],
    ) async throws -> ProcessResourceInventory

    private let observe: Observe
    private let sample: Sample

    public init(observe: @escaping Observe) {
        self.init(observe: observe) { roots, owners in
            try await ProcessSampler.sample(roots: roots, owners: owners)
        }
    }

    package init(observe: @escaping Observe, sample: @escaping Sample) {
        self.observe = observe
        self.sample = sample
    }

    public func read() async throws -> ProcessResourceMeasurement {
        try Task.checkCancellation()
        let before = try await observe()
        guard before.isValid else { throw ProcessResourceMeasurementError.invalidObservation }
        let inventory = try await sample(before.bindings.map(\.root), before.owners)
        try Task.checkCancellation()
        let after = try await observe()
        guard after.isValid, before.hasSameBindings(as: after) else {
            throw ProcessResourceMeasurementError.bindingsChanged
        }
        try Task.checkCancellation()
        return .init(observation: after, inventory: inventory)
    }
}
