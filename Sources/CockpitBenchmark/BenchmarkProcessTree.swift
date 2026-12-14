import Darwin
import Foundation

struct BenchmarkProcessTree: Equatable, Sendable {
    let roots: Set<Int32>
    let groups: Set<Int32>
    let initialProcesses: Set<BenchmarkTrackedProcess>

    static func capture(roots: [Int32], rows: [BenchmarkProcessRow]) throws -> Self {
        let rootSet = Set(roots)
        guard !rootSet.isEmpty, rootSet.count == roots.count else {
            throw BenchmarkProcessTreeError.missingRoot
        }
        guard Set(rows.map(\.processIdentifier)).count == rows.count else {
            throw BenchmarkProcessTreeError.processIdentityMismatch
        }
        let rootRows = rows.filter { rootSet.contains($0.processIdentifier) }
        guard rootRows.count == rootSet.count else { throw BenchmarkProcessTreeError.missingRoot }
        let groups = Set(rootRows.map(\.groupIdentifier))
        guard groups.count == rootSet.count,
              groups.allSatisfy({ $0 > 1 && rootSet.contains($0) && $0 != getpgrp() })
        else {
            throw BenchmarkProcessTreeError.unsafeProcessGroup
        }
        let descendants = descendantIdentifiers(of: rootSet, rows: rows)
        let selected = rows.filter {
            rootSet.contains($0.processIdentifier)
                || descendants.contains($0.processIdentifier)
                || groups.contains($0.groupIdentifier)
        }
        let tracked = try Set(hydrated(selected).map(trackedProcess))
        return .init(roots: rootSet, groups: groups, initialProcesses: tracked)
    }

    static func captureKernelBoundRoots(_ roots: [Int32]) throws -> Self {
        let rows = try roots.map { processIdentifier in
            let groupIdentifier = getpgid(processIdentifier)
            guard groupIdentifier > 1,
                  let startIdentity = BenchmarkProcessStartIdentity.capture(processIdentifier),
                  let executablePath = BenchmarkProcessExecutablePath.capture(processIdentifier)
            else {
                throw BenchmarkProcessTreeError.identityUnavailable
            }
            return BenchmarkProcessRow(
                processIdentifier: processIdentifier,
                parentIdentifier: 0,
                groupIdentifier: groupIdentifier,
                startIdentity: startIdentity,
                executablePath: executablePath,
            )
        }
        return try capture(roots: roots, rows: rows)
    }

    static func captureKernelBoundRootsEventually(
        _ roots: [Int32],
        expectedExecutablePath: String,
        wrapperExecutablePath: String = BenchmarkProcessGroupLauncher.executableURL.path,
        timeout: Duration = .seconds(1),
    ) async throws -> Self {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let initialIdentities = try Dictionary(uniqueKeysWithValues: roots.map { processIdentifier in
            guard let identity = BenchmarkProcessStartIdentity.capture(processIdentifier) else {
                throw BenchmarkProcessTreeError.identityUnavailable
            }
            return (processIdentifier, identity)
        })
        let expectedPath = try canonicalExecutablePath(expectedExecutablePath)
        let wrapperPath = try canonicalExecutablePath(wrapperExecutablePath)
        var lastError: (any Error)?
        repeat {
            do {
                guard roots.allSatisfy({ BenchmarkProcessStartIdentity.capture($0) == initialIdentities[$0] }) else {
                    throw BenchmarkProcessTreeError.processIdentityMismatch
                }
                let tree = try captureKernelBoundRoots(roots)
                if let failure = executableBindingFailure(
                    roots: roots,
                    processes: tree.initialProcesses,
                    expectedPath: expectedPath,
                    wrapperPath: wrapperPath,
                ) {
                    throw failure
                }
                return tree
            } catch {
                lastError = error
            }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw lastError ?? BenchmarkProcessTreeError.missingRoot
    }

    func matchingProcesses(in rows: [BenchmarkProcessRow]) throws -> Set<BenchmarkTrackedProcess> {
        let initialIdentifiers = Set(initialProcesses.map(\.processIdentifier))
        let relevantRows = try Self.hydrated(rows.filter {
            initialIdentifiers.contains($0.processIdentifier) || groups.contains($0.groupIdentifier)
        })
        let currentByPID = try Self.processesByIdentifier(relevantRows)
        let boundGroups = try Set(boundGroupLeaders(currentByPID: currentByPID).map(\.groupIdentifier))
        var initialByPID: [Int32: BenchmarkTrackedProcess] = [:]
        for process in initialProcesses {
            guard initialByPID.updateValue(process, forKey: process.processIdentifier) == nil else {
                throw BenchmarkProcessTreeError.processIdentityMismatch
            }
        }
        return try Set(relevantRows.compactMap { row in
            let initial = initialByPID[row.processIdentifier]
            guard initial != nil || groups.contains(row.groupIdentifier) else {
                return nil
            }
            let current = try Self.trackedProcess(row)
            if groups.contains(row.groupIdentifier) {
                if boundGroups.contains(row.groupIdentifier) || current == initial {
                    return current
                }
                throw BenchmarkProcessTreeError.processIdentityMismatch
            }
            if let initial {
                return current == initial ? current : nil
            }
            return nil
        })
    }

    func signalTargets(in rows: [BenchmarkProcessRow]) throws -> BenchmarkProcessSignalTargets {
        let matching = try matchingProcesses(in: rows)
        let currentByPID = try Self.processesByIdentifier(matching.map { process in
            BenchmarkProcessRow(
                processIdentifier: process.processIdentifier,
                parentIdentifier: 0,
                groupIdentifier: process.groupIdentifier,
                startIdentity: process.startIdentity,
                executablePath: process.executablePath,
            )
        })
        let leaders = try boundGroupLeaders(currentByPID: currentByPID)
        return BenchmarkProcessSignalTargets(
            groupLeaders: leaders,
            processes: matching,
        )
    }

    func sampleRows(in rows: [BenchmarkProcessRow]) throws -> [BenchmarkProcessRow] {
        let matching = try matchingProcesses(in: rows)
        let identifiers = Set(matching.map(\.processIdentifier))
        guard roots.isSubset(of: identifiers),
              groups.isSubset(of: Set(matching.map(\.groupIdentifier)))
        else {
            throw BenchmarkProcessTreeError.missingRoot
        }
        let selected = rows.filter { identifiers.contains($0.processIdentifier) }
        guard selected.count == matching.count else {
            throw BenchmarkProcessTreeError.processIdentityMismatch
        }
        return try selected.map { row in
            guard let process = matching.first(where: { $0.processIdentifier == row.processIdentifier }),
                  process.groupIdentifier == row.groupIdentifier
            else {
                throw BenchmarkProcessTreeError.processIdentityMismatch
            }
            return BenchmarkProcessRow(
                processIdentifier: row.processIdentifier,
                parentIdentifier: row.parentIdentifier,
                groupIdentifier: row.groupIdentifier,
                startIdentity: process.startIdentity,
                executablePath: process.executablePath,
                rssKilobytes: row.rssKilobytes,
                cpuTimeSeconds: row.cpuTimeSeconds,
            )
        }
    }

    func combining(_ other: Self) throws -> Self {
        let combinedRoots = roots.union(other.roots)
        let combinedGroups = groups.union(other.groups)
        guard combinedRoots == combinedGroups,
              !combinedGroups.contains(getpgrp())
        else {
            throw BenchmarkProcessTreeError.unsafeProcessGroup
        }
        guard overlappingRootsMatch(other) else { throw BenchmarkProcessTreeError.processIdentityMismatch }
        let processes = initialProcesses.union(other.initialProcesses)
        guard Set(processes.map(\.processIdentifier)).count == processes.count else {
            throw BenchmarkProcessTreeError.processIdentityMismatch
        }
        return .init(roots: combinedRoots, groups: combinedGroups, initialProcesses: processes)
    }

    private func overlappingRootsMatch(_ other: Self) -> Bool {
        roots.intersection(other.roots).allSatisfy { root in
            let current = initialProcesses.filter { $0.processIdentifier == root }
            let candidate = other.initialProcesses.filter { $0.processIdentifier == root }
            return current.count == 1 && candidate.count == 1 && current.first == candidate.first
        }
    }

    private func boundGroupLeaders(
        currentByPID: [Int32: BenchmarkProcessRow],
    ) throws -> Set<BenchmarkTrackedProcess> {
        var leaders: Set<BenchmarkTrackedProcess> = []
        for group in groups {
            let expected = initialProcesses.filter {
                $0.processIdentifier == group && $0.groupIdentifier == group
            }
            guard expected.count == 1, let expectedLeader = expected.first else {
                throw BenchmarkProcessTreeError.processIdentityMismatch
            }
            guard let currentRow = currentByPID[group] else { continue }
            let currentLeader = try Self.trackedProcess(currentRow)
            guard currentLeader == expectedLeader else {
                throw BenchmarkProcessTreeError.processIdentityMismatch
            }
            leaders.insert(currentLeader)
        }
        return leaders
    }
}

private extension BenchmarkProcessTree {
    static func hydrated(_ rows: [BenchmarkProcessRow]) throws -> [BenchmarkProcessRow] {
        try rows.map { row in
            if row.startIdentity != nil, row.executablePath?.first == "/" {
                return row
            }
            guard let startIdentity = BenchmarkProcessStartIdentity.capture(row.processIdentifier),
                  let executablePath = BenchmarkProcessExecutablePath.capture(row.processIdentifier)
            else {
                throw BenchmarkProcessTreeError.identityUnavailable
            }
            return BenchmarkProcessRow(
                processIdentifier: row.processIdentifier,
                parentIdentifier: row.parentIdentifier,
                groupIdentifier: row.groupIdentifier,
                startIdentity: startIdentity,
                executablePath: executablePath,
                rssKilobytes: row.rssKilobytes,
                cpuTimeSeconds: row.cpuTimeSeconds,
            )
        }
    }

    static func descendantIdentifiers(
        of roots: Set<Int32>,
        rows: [BenchmarkProcessRow],
    ) -> Set<Int32> {
        var result: Set<Int32> = []
        var frontier = Array(roots)
        while let parent = frontier.popLast() {
            for row in rows where row.parentIdentifier == parent && !result.contains(row.processIdentifier) {
                result.insert(row.processIdentifier)
                frontier.append(row.processIdentifier)
            }
        }
        return result
    }

    static func trackedProcess(_ row: BenchmarkProcessRow) throws -> BenchmarkTrackedProcess {
        guard let startIdentity = row.startIdentity,
              let executablePath = row.executablePath,
              executablePath.first == "/"
        else {
            throw BenchmarkProcessTreeError.identityUnavailable
        }
        return BenchmarkTrackedProcess(
            processIdentifier: row.processIdentifier,
            groupIdentifier: row.groupIdentifier,
            startIdentity: startIdentity,
            executablePath: executablePath,
        )
    }

    static func processesByIdentifier(
        _ rows: [BenchmarkProcessRow],
    ) throws -> [Int32: BenchmarkProcessRow] {
        var result: [Int32: BenchmarkProcessRow] = [:]
        for row in rows {
            guard result.updateValue(row, forKey: row.processIdentifier) == nil else {
                throw BenchmarkProcessTreeError.processIdentityMismatch
            }
        }
        return result
    }
}

enum BenchmarkProcessTreeError: Error, Equatable {
    case identityUnavailable
    case processListCommandFailed
    case processListParseFailed
    case missingRoot
    case processIdentityMismatch
    case unsafeProcessGroup
    case wrapperStillExecuting
}
