import Foundation

/// What the host can actually carry right now (SPAR-AC-6, K1): measured values, never a fixed cap.
/// A missing measurement stays nil and is named as such; it never becomes a zero or a guess.
public struct HostResourceMeasurement: Equatable, Sendable {
    public var capturedAt: Date
    /// Free and inactive pages as the host reports them.
    public var availableMemoryBytes: UInt64?
    public var pressure: String?
    /// What the volume of the project's worktrees can still take (important usage capacity).
    public var freeDiskBytes: UInt64?
    /// Delegations the provider's daily budget still allows; nil when no budget is known.
    public var providerRemainingDelegations: Int?
    /// Writing workers already admitted; the budget is an upper bound, not a reservation.
    public var occupiedWriters: Int

    public init(
        capturedAt: Date = Date(), availableMemoryBytes: UInt64? = nil, pressure: String? = nil,
        freeDiskBytes: UInt64? = nil, providerRemainingDelegations: Int? = nil, occupiedWriters: Int = 0,
    ) {
        self.capturedAt = capturedAt
        self.availableMemoryBytes = availableMemoryBytes
        self.pressure = pressure
        self.freeDiskBytes = freeDiskBytes
        self.providerRemainingDelegations = providerRemainingDelegations
        self.occupiedWriters = occupiedWriters
    }
}

/// The upper bound derived from one measurement. There is no fixed worker limit (K1): writing
/// workers are not a heavy phase, so the bound comes from memory, disk and the provider's budget.
public struct WorkerCapacityBudget: Equatable, Sendable {
    public var concurrentWriters: Int
    /// One slot per host, never more; builds, tests and deploys queue instead of being refused.
    public var buildSlotsPerHost: Int
    /// Which measurement set the bound, in the order they applied; the receipt names them.
    public var boundedBy: [String]
    /// Measurements that were missing; they widen nothing and are reported, not invented.
    public var unmeasured: [String]

    public init(concurrentWriters: Int, buildSlotsPerHost: Int = 1, boundedBy: [String], unmeasured: [String]) {
        self.concurrentWriters = max(1, concurrentWriters)
        self.buildSlotsPerHost = buildSlotsPerHost
        self.boundedBy = boundedBy
        self.unmeasured = unmeasured
    }

    /// One line for the start receipt and the settings: the bound and what carried it.
    public var note: String {
        let bound = "Worker-Obergrenze \(concurrentWriters) aus " + boundedBy.joined(separator: ", ")
        let missing = unmeasured.isEmpty ? "" : "; nicht gemessen: " + unmeasured.joined(separator: ", ")
        return bound + missing + "."
    }
}

/// Derives the worker bound from measured resources (SPAR-AC-6). The per-worker footprints are the
/// planning constants of this rule, not measurements: they state how much room one worker needs.
public enum WorkerCapacityRule {
    /// One writing worker's working set (process, CLI, build cache) in bytes.
    public static let memoryPerWriterBytes: UInt64 = 2 * 1024 * 1024 * 1024
    /// Worktree, checkout and build output one worker needs on disk in bytes.
    public static let diskPerWriterBytes: UInt64 = 4 * 1024 * 1024 * 1024
    /// Warned memory pressure halves the bound; critical takes one writer, the minimum.
    public static func pressureFactor(_ pressure: String?) -> Double {
        switch pressure?.lowercased() {
        case "critical": 0
        case "warning": 0.5
        default: 1
        }
    }

    /// The bound is the smallest of the measured limits; a missing measurement names itself.
    public static func budget(_ measurement: HostResourceMeasurement) -> WorkerCapacityBudget {
        var limits: [(String, Int)] = []
        var missing: [String] = []
        if let memory = measurement.availableMemoryBytes {
            let factor = pressureFactor(measurement.pressure)
            let byMemory = Int(Double(memory / memoryPerWriterBytes) * factor)
            limits.append(("Speicher \(bytes(memory)) frei", byMemory))
        } else {
            missing.append("Speicher")
        }
        if let disk = measurement.freeDiskBytes {
            limits.append(("Platte \(bytes(disk)) frei", Int(disk / diskPerWriterBytes)))
        } else {
            missing.append("Plattenplatz")
        }
        if let remaining = measurement.providerRemainingDelegations {
            limits.append(("Anbieterlimit \(remaining) Aufträge", remaining))
        } else {
            missing.append("Anbieterlimit")
        }
        // Nothing measured means one writer, never unlimited: the mode stays fail closed (ADR 0057).
        guard let smallest = limits.min(by: { $0.1 < $1.1 }) else {
            return .init(
                concurrentWriters: 1,
                boundedBy: ["keine Messung: ein schreibender Worker"],
                unmeasured: missing,
            )
        }
        let bounded = limits.filter { $0.1 == smallest.1 }.map(\.0)
        return .init(
            concurrentWriters: max(1, smallest.1), boundedBy: bounded.isEmpty ? [smallest.0] : bounded,
            unmeasured: missing,
        )
    }

    /// The admission answer for the next writing worker: admitted, or refused with the measured reason.
    public static func admits(_ measurement: HostResourceMeasurement)
        -> (budget: WorkerCapacityBudget, admitted: Bool) {
        let budget = budget(measurement)
        return (budget, measurement.occupiedWriters < budget.concurrentWriters)
    }

    public static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(value, UInt64(Int64.max))), countStyle: .memory)
    }
}
