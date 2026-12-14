import Foundation
import PerformanceSupport

struct BenchmarkIdleProcessSample: Equatable, Sendable {
    let processCount: Int
    let boundSessionRootCount: Int
    let boundSessionGroupCount: Int
    let cpuTimeWindowMilliseconds: Double
    let appRSSKilobytes: Int
    let childRSSKilobytes: Int
    let appCPUPercent: Double
    let childCPUPercent: Double
    let processMemory: [BenchmarkProcessMemory]

    var totalRSSKilobytes: Int {
        appRSSKilobytes + childRSSKilobytes
    }

    var totalCPUPercent: Double {
        appCPUPercent + childCPUPercent
    }
}

struct BenchmarkIdleProcessSampler: Sendable {
    let lister: any BenchmarkProcessListing

    init(lister: any BenchmarkProcessListing = SystemBenchmarkProcessLister()) {
        self.lister = lister
    }

    func sample(
        benchmarkPID: Int32,
        processTree: BenchmarkProcessTree,
        windowMilliseconds: Int,
    ) async throws -> BenchmarkIdleProcessSample {
        let clock = ContinuousClock()
        let startRows = try await snapshotRows(
            benchmarkPID: benchmarkPID,
            processTree: processTree,
        )
        let startedAt = clock.now
        try await Task.sleep(for: .milliseconds(windowMilliseconds))
        let endRows = try await snapshotRows(
            benchmarkPID: benchmarkPID,
            processTree: processTree,
        )
        let elapsedMilliseconds = milliseconds(clock.now - startedAt)
        return try Self.validatedSample(
            benchmarkPID: benchmarkPID,
            processTree: processTree,
            startRows: startRows,
            endRows: endRows,
            elapsedMilliseconds: elapsedMilliseconds,
            minimumWindowMilliseconds: Double(windowMilliseconds),
            footprints: Self.footprints(of: endRows),
        )
    }

    package static func validatedSample(
        benchmarkPID: Int32,
        processTree: BenchmarkProcessTree,
        startRows: [BenchmarkProcessRow],
        endRows: [BenchmarkProcessRow],
        elapsedMilliseconds: Double,
        minimumWindowMilliseconds: Double,
        footprints: [Int32: Int] = [:],
    ) throws -> BenchmarkIdleProcessSample {
        try validateWindow(
            benchmarkPID: benchmarkPID,
            elapsedMilliseconds: elapsedMilliseconds,
            minimumWindowMilliseconds: minimumWindowMilliseconds,
        )
        let (startApp, endApp) = try validatedAppRows(
            benchmarkPID: benchmarkPID,
            startRows: startRows,
            endRows: endRows,
        )

        let startSessions = try processTree.sampleRows(in: startRows)
        let endSessions = try processTree.sampleRows(in: endRows)
        let startByIdentity = try rowsByIdentity(startSessions)
        let endByIdentity = try rowsByIdentity(endSessions)
        guard Set(startByIdentity.keys) == Set(endByIdentity.keys) else {
            throw BenchmarkIdleProcessSampleError.processSetChanged
        }

        let elapsedSeconds = elapsedMilliseconds / 1000
        let appCPU = try cpuPercent(start: startApp, end: endApp, elapsedSeconds: elapsedSeconds)
        let (childCPU, childRSS) = try childMetrics(
            startByIdentity: startByIdentity,
            endByIdentity: endByIdentity,
            elapsedSeconds: elapsedSeconds,
        )
        guard childCPU.isFinite else { throw BenchmarkIdleProcessSampleError.invalidMetrics }
        let appRSS = try requiredRSS(endApp)
        guard !appRSS.addingReportingOverflow(childRSS).overflow else {
            throw BenchmarkIdleProcessSampleError.invalidMetrics
        }

        return try BenchmarkIdleProcessSample(
            processCount: endSessions.count + 1,
            boundSessionRootCount: processTree.roots.count,
            boundSessionGroupCount: processTree.groups.count,
            cpuTimeWindowMilliseconds: elapsedMilliseconds,
            appRSSKilobytes: appRSS,
            childRSSKilobytes: childRSS,
            appCPUPercent: appCPU,
            childCPUPercent: childCPU,
            processMemory: processMemory(of: [endApp] + endSessions, footprints: footprints),
        )
    }
}

private extension BenchmarkIdleProcessSampler {
    /// Only the app and bound session rows carry a birth identity here; foreign processes are never read.
    static func footprints(of rows: [BenchmarkProcessRow]) -> [Int32: Int] {
        rows.reduce(into: [:]) { result, row in
            guard let identity = row.startIdentity,
                  let bytes = ProcessFootprint.bytes(
                      for: row.processIdentifier,
                      expected: .init(seconds: identity.seconds, microseconds: identity.microseconds),
                  )
            else { return }
            result[row.processIdentifier] = Int(bytes / 1024)
        }
    }

    func snapshotRows(
        benchmarkPID: Int32,
        processTree: BenchmarkProcessTree,
    ) async throws -> [BenchmarkProcessRow] {
        let rows = try await lister.rows()
        let matchingIndices = rows.indices.filter { rows[$0].processIdentifier == benchmarkPID }
        guard matchingIndices.count == 1,
              let startIdentity = BenchmarkProcessStartIdentity.capture(benchmarkPID),
              let executablePath = BenchmarkProcessExecutablePath.capture(benchmarkPID)
        else {
            throw BenchmarkIdleProcessSampleError.missingIdentity
        }
        let sessionRows = try processTree.sampleRows(in: rows)
        let sessionsByProcessIdentifier = Dictionary(uniqueKeysWithValues: sessionRows.map {
            ($0.processIdentifier, $0)
        })
        let index = matchingIndices[0]
        let row = rows[index]
        let appRow = BenchmarkProcessRow(
            processIdentifier: row.processIdentifier,
            parentIdentifier: row.parentIdentifier,
            groupIdentifier: row.groupIdentifier,
            startIdentity: startIdentity,
            executablePath: executablePath,
            rssKilobytes: row.rssKilobytes,
            cpuTimeSeconds: row.cpuTimeSeconds,
        )
        return rows.map { row in
            if row.processIdentifier == benchmarkPID {
                return appRow
            }
            return sessionsByProcessIdentifier[row.processIdentifier] ?? row
        }
    }

    static func processMemory(
        of rows: [BenchmarkProcessRow],
        footprints: [Int32: Int],
    ) throws -> [BenchmarkProcessMemory] {
        try rows.map { row in
            try BenchmarkProcessMemory(
                processIdentifier: row.processIdentifier,
                groupIdentifier: row.groupIdentifier,
                rssKilobytes: requiredRSS(row),
                footprintKilobytes: footprints[row.processIdentifier],
            )
        }
    }

    static func childMetrics(
        startByIdentity: [BenchmarkTrackedProcess: BenchmarkProcessRow],
        endByIdentity: [BenchmarkTrackedProcess: BenchmarkProcessRow],
        elapsedSeconds: Double,
    ) throws -> (cpu: Double, rss: Int) {
        var cpu = 0.0
        var rss = 0
        for (identity, start) in startByIdentity {
            guard let end = endByIdentity[identity] else {
                throw BenchmarkIdleProcessSampleError.processSetChanged
            }
            cpu += try cpuPercent(start: start, end: end, elapsedSeconds: elapsedSeconds)
            rss = try addingRSS(rss, row: end)
        }
        return (cpu, rss)
    }

    static func validatedAppRows(
        benchmarkPID: Int32,
        startRows: [BenchmarkProcessRow],
        endRows: [BenchmarkProcessRow],
    ) throws -> (BenchmarkProcessRow, BenchmarkProcessRow) {
        guard let start = uniqueRow(benchmarkPID, in: startRows),
              let end = uniqueRow(benchmarkPID, in: endRows),
              try identity(start) == identity(end)
        else {
            throw BenchmarkIdleProcessSampleError.appIdentityChanged
        }
        return (start, end)
    }

    static func validateWindow(
        benchmarkPID: Int32,
        elapsedMilliseconds: Double,
        minimumWindowMilliseconds: Double,
    ) throws {
        guard benchmarkPID > 0,
              minimumWindowMilliseconds > 0,
              elapsedMilliseconds.isFinite,
              elapsedMilliseconds >= minimumWindowMilliseconds
        else {
            throw BenchmarkIdleProcessSampleError.invalidWindow
        }
    }

    static func uniqueRow(_ processIdentifier: Int32, in rows: [BenchmarkProcessRow]) -> BenchmarkProcessRow? {
        let matches = rows.filter { $0.processIdentifier == processIdentifier }
        return matches.count == 1 ? matches[0] : nil
    }

    static func identity(_ row: BenchmarkProcessRow) throws -> BenchmarkTrackedProcess {
        guard let startIdentity = row.startIdentity,
              let executablePath = row.executablePath,
              executablePath.first == "/"
        else {
            throw BenchmarkIdleProcessSampleError.missingIdentity
        }
        return BenchmarkTrackedProcess(
            processIdentifier: row.processIdentifier,
            groupIdentifier: row.groupIdentifier,
            startIdentity: startIdentity,
            executablePath: executablePath,
        )
    }

    static func rowsByIdentity(
        _ rows: [BenchmarkProcessRow],
    ) throws -> [BenchmarkTrackedProcess: BenchmarkProcessRow] {
        var result: [BenchmarkTrackedProcess: BenchmarkProcessRow] = [:]
        for row in rows {
            guard try result.updateValue(row, forKey: identity(row)) == nil else {
                throw BenchmarkIdleProcessSampleError.processSetChanged
            }
        }
        return result
    }

    static func cpuPercent(
        start: BenchmarkProcessRow,
        end: BenchmarkProcessRow,
        elapsedSeconds: Double,
    ) throws -> Double {
        guard let startCPU = start.cpuTimeSeconds,
              let endCPU = end.cpuTimeSeconds,
              startCPU.isFinite, endCPU.isFinite,
              startCPU >= 0, endCPU >= startCPU
        else {
            throw BenchmarkIdleProcessSampleError.nonMonotonicCPUTime
        }
        let percent = (endCPU - startCPU) / elapsedSeconds * 100
        guard percent.isFinite, percent >= 0 else {
            throw BenchmarkIdleProcessSampleError.invalidMetrics
        }
        return percent
    }

    static func requiredRSS(_ row: BenchmarkProcessRow) throws -> Int {
        guard let rss = row.rssKilobytes, rss >= 0 else {
            throw BenchmarkIdleProcessSampleError.invalidMetrics
        }
        return rss
    }

    static func addingRSS(_ total: Int, row: BenchmarkProcessRow) throws -> Int {
        let result = try total.addingReportingOverflow(requiredRSS(row))
        guard !result.overflow else { throw BenchmarkIdleProcessSampleError.invalidMetrics }
        return result.partialValue
    }
}

enum BenchmarkIdleProcessSampleError: Error, Equatable {
    case appIdentityChanged
    case invalidMetrics
    case invalidWindow
    case missingIdentity
    case nonMonotonicCPUTime
    case processSetChanged
}
