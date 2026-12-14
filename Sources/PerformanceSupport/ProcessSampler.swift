import Darwin
import Foundation

public enum ProcessSampler {
    public static func sample(rootPID: Int32) async throws -> ProcessTreeSample {
        try await Task.detached {
            let snapshot = try processOutput()
            return try validatedSample(
                rootPID: rootPID,
                output: snapshot.output,
                excluding: [snapshot.samplerPID],
            )
        }.value
    }

    package static func validatedSample(
        rootPID: Int32,
        output: Data,
        excluding excludedProcessIdentifiers: Set<Int32> = [],
    ) throws -> ProcessTreeSample {
        guard rootPID > 0 else { throw ProcessSampleError.incompleteEvidence }
        let rows = try ProcessSnapshot.rows(from: output)
        guard let root = rows.first(where: { $0.pid == rootPID }) else {
            throw ProcessSampleError.missingRoot
        }
        let descendants = ProcessSnapshot.descendantPIDs(of: rootPID, rows: rows)
        let children = rows.filter {
            descendants.contains($0.pid) && !excludedProcessIdentifiers.contains($0.pid)
        }
        let childRSSKilobytes = try ProcessSnapshot.sumRSS(children)
        let childCPUPercent = try ProcessSnapshot.sumCPU(children)
        guard !excludedProcessIdentifiers.contains(rootPID),
              !root.rssKilobytes.addingReportingOverflow(childRSSKilobytes).overflow,
              (root.cpuPercent + childCPUPercent).isFinite
        else {
            throw ProcessSampleError.incompleteEvidence
        }
        return ProcessTreeSample(
            processCount: children.count + 1,
            appRSSKilobytes: root.rssKilobytes,
            childRSSKilobytes: childRSSKilobytes,
            appCPUPercent: root.cpuPercent,
            childCPUPercent: childCPUPercent,
        )
    }
}
