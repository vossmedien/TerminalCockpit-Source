import Foundation

/// One sampled process. Only its role is reported, never its name, path or PID.
struct BenchmarkProcessMemory: Equatable, Sendable {
    let processIdentifier: Int32
    let groupIdentifier: Int32
    let rssKilobytes: Int
    /// `phys_footprint`; nil when the kernel did not return it for this exact process.
    let footprintKilobytes: Int?
}

/// Additional to RSS and never part of a budget: the 256 MiB limit stays bound to the RSS of the tree.
/// Footprint counts compressed and swapped pages that RSS omits. RSS counts shared pages that footprint omits.
struct BenchmarkFootprintEvidence: Codable, Equatable, Sendable {
    /// Samples in which every process returned a footprint. Totals use these samples only.
    let completeSampleCount: Int
    let appFootprintKilobytesMax: Int?
    let totalFootprintKilobytesMax: Int?
    let normalizedTotalFootprintKilobytesPerSessionMax: Double?
    let sessions: [Session]
    /// Every process of the complete sample with the highest total footprint.
    let processesAtPeak: [Process]

    struct Session: Codable, Equatable, Sendable {
        let sessionIndex: Int
        let processCountMax: Int
        let rssKilobytesMax: Int
        let footprintKilobytesMax: Int?
    }

    struct Process: Codable, Equatable, Sendable {
        enum Role: String, Codable, Sendable {
            case benchmarkApp = "benchmark_app"
            case sessionRoot = "session_root"
            case sessionChild = "session_child"
        }

        let role: Role
        /// Launch order; nil for the app and for a child that left its session's process group.
        let sessionIndex: Int?
        let rssKilobytes: Int
        let footprintKilobytes: Int?
    }

    /// `rootIdentifiers` is in launch order; each session root leads its own process group.
    static func summarize(
        samples: [[BenchmarkProcessMemory]],
        benchmarkPID: Int32,
        rootIdentifiers: [Int32],
    ) -> Self? {
        guard !samples.isEmpty else { return nil }
        let complete = samples.compactMap { sample in total(sample).map { (sample: sample, footprint: $0) } }
        let peak = complete.max { $0.footprint < $1.footprint }
        let sessions = rootIdentifiers.enumerated().map { index, root in
            let perSample = samples.map { $0.filter { $0.groupIdentifier == root } }
            return Session(
                sessionIndex: index,
                processCountMax: perSample.map(\.count).max() ?? 0,
                rssKilobytesMax: perSample.map { $0.map(\.rssKilobytes).reduce(0, +) }.max() ?? 0,
                footprintKilobytesMax: perSample.compactMap(total).max(),
            )
        }
        return Self(
            completeSampleCount: complete.count,
            appFootprintKilobytesMax: samples
                .compactMap { $0.first { $0.processIdentifier == benchmarkPID }?.footprintKilobytes }.max(),
            totalFootprintKilobytesMax: peak?.footprint,
            normalizedTotalFootprintKilobytesPerSessionMax: rootIdentifiers.isEmpty
                ? nil : peak.map { Double($0.footprint) / Double(rootIdentifiers.count) },
            sessions: sessions,
            processesAtPeak: (peak?.sample ?? []).map { memory in
                Process(
                    role: memory.processIdentifier == benchmarkPID ? .benchmarkApp
                        : rootIdentifiers.contains(memory.processIdentifier) ? .sessionRoot : .sessionChild,
                    sessionIndex: rootIdentifiers.firstIndex(of: memory.groupIdentifier),
                    rssKilobytes: memory.rssKilobytes,
                    footprintKilobytes: memory.footprintKilobytes,
                )
            },
        )
    }

    /// nil instead of a partial sum as soon as one process is missing.
    private static func total(_ processes: [BenchmarkProcessMemory]) -> Int? {
        let footprints = processes.compactMap(\.footprintKilobytes)
        return processes.isEmpty || footprints.count != processes.count ? nil : footprints.reduce(0, +)
    }
}
