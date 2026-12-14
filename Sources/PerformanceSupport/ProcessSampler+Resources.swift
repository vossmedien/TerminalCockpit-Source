import Foundation

public extension ProcessSampler {
    /// One ps snapshot for all roots. Native birth identities bracket the measurement.
    /// Observation only: never opens endpoints, attaches, launches agents or sends signals.
    static func sample(
        roots: [ProcessResourceRoot], owners: [ProcessResourceOwner],
    ) async throws -> ProcessResourceInventory {
        try await Task.detached {
            let before = try ProcessIdentities.captureAll()
            let snapshot = try processOutput()
            let capturedAt = Date()
            let rows = try ProcessSnapshot.rows(from: snapshot.output)
                .filter { $0.pid != snapshot.samplerPID }
            let identifiers = ProcessSnapshot.scopePIDs(
                of: Set(roots.map(\.processIdentifier)), childrenByParent: ProcessSnapshot.childrenByParent(in: rows),
            )
            let after = ProcessIdentities.capture(identifiers)
            var footprints: [Int32: UInt64] = [:]
            // Bound native work even for an unexpectedly large tool tree; remaining values stay nil.
            // A future incremental reader can cover larger trees without blocking a sample.
            for pid in identifiers.sorted().prefix(512) where before[pid] == after[pid] {
                footprints[pid] = ProcessFootprint.bytes(for: pid, expected: after[pid])
            }
            return try ProcessResourceProjection.inventory(
                roots: roots, owners: owners, rows: rows, before: before, after: after,
                capturedAt: capturedAt, logicalProcessorCount: ProcessInfo.processInfo.processorCount,
                footprints: footprints,
            )
        }.value
    }

    package static func validatedInventory(
        roots: [ProcessResourceRoot], owners: [ProcessResourceOwner], output: Data,
        before: [Int32: ProcessStartIdentity], after: [Int32: ProcessStartIdentity],
        logicalProcessorCount: Int = 1,
    ) throws -> ProcessResourceInventory {
        try ProcessResourceProjection.inventory(
            roots: roots, owners: owners, rows: ProcessSnapshot.rows(from: output),
            before: before, after: after, capturedAt: Date(), logicalProcessorCount: logicalProcessorCount,
        )
    }
}
