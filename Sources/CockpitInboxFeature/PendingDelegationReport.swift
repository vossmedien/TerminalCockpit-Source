import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// The existing report filename and unchanged bytes, retained until a durable consumer accepts them.
public struct PendingDelegationReport: Sendable, Identifiable {
    public let id: String
    public let report: DelegationReport
    public let data: Data
    fileprivate let directory: URL

    init(id: String, report: DelegationReport, data: Data, directory: URL) {
        self.id = id
        self.report = report
        self.data = data
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidFile, differentInbox, changed
    }
}

public extension DelegationInbox {
    /// Malformed reports remain on disk for clarification, just like unreadable or indirect files.
    /// One listing revision of the inbox stands for its reports: report files are immutable and
    /// published by rename, yet every caller took two attribute reads per report (TC#90).
    func pendingReports() -> [PendingDelegationReport] {
        (try? InboxListingCache.shared.receipts(in: directory, kind: "pending-reports") {
            listPendingReports()
        }) ?? listPendingReports()
    }

    private func listPendingReports() -> [PendingDelegationReport] {
        let names = Self.reportNames((try? InboxListingCache.shared.names(in: directory)) ?? [])
        return Self.decodedReports(names, in: directory)
    }

    /// Reports moved aside by `quarantineReport`, oldest first; the inbox never lists them as pending.
    func quarantinedReports() -> [PendingDelegationReport] {
        let folder = quarantineDirectory
        let names = Self.reportNames((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        return Self.decodedReports(names, in: folder)
    }

    /// Moves one quarantined report back under its unchanged name, so the next pass delivers it through
    /// its unchanged intent. Never overwrites: a report of the same name already pending stays the only one.
    func restoreQuarantinedReport(_ pending: PendingDelegationReport) throws {
        try validateReportName(pending.id)
        let folder = quarantineDirectory
        guard folder.standardizedFileURL.resolvingSymlinksInPath() == pending.directory else {
            throw PendingDelegationReport.Failure.differentInbox
        }
        let source = folder.appendingPathComponent(pending.id, isDirectory: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw PendingDelegationReport.Failure.invalidFile
        }
        guard try Data(contentsOf: source) == pending.data else { throw PendingDelegationReport.Failure.changed }
        let target = directory.appendingPathComponent(pending.id, isDirectory: false)
        try FileManager.default.moveItem(at: source, to: target)
    }

    private var quarantineDirectory: URL {
        directory.appendingPathComponent("quarantine", isDirectory: true)
    }

    private static func decodedReports(_ names: [String], in folder: URL) -> [PendingDelegationReport] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let listed = names.map { folder.appendingPathComponent($0, isDirectory: false).path }
        PendingReportCache.shared.retain(Set(listed), folder: folder.appendingPathComponent("_").path)
        return names.compactMap { name -> PendingDelegationReport? in
            let url = folder.appendingPathComponent(name, isDirectory: false)
            guard (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType)
                == .typeRegular else { return nil }
            let stamp = PendingReportCache.stamp(url)
            if let stamp, let cached = PendingReportCache.shared.report(url.path, stamp: stamp) {
                return cached
            }
            guard let data = try? Data(contentsOf: url),
                  let report = try? decoder.decode(DelegationReport.self, from: data) else { return nil }
            let pending = PendingDelegationReport(id: name, report: report, data: data, directory: folder)
            if let stamp {
                PendingReportCache.shared.store(pending, path: url.path, stamp: stamp)
            }
            return pending
        }.sorted {
            $0.report.createdAt == $1.report.createdAt ? $0.id < $1.id : $0.report.createdAt < $1.report.createdAt
        }
    }

    /// The delegation IDs of all pending reports, listed again only after the inbox changed. Every
    /// ended worker asked `pendingReports()` per housekeeping pass, each listing and stat-ing every
    /// report (1704: ~8 % app CPU with 630 worker links). Report files are immutable once written.
    func pendingReportDelegationIDs() -> Set<String> {
        (try? InboxListingCache.shared.receipts(in: directory, kind: "pending-report-delegations") {
            [Set(pendingReports().map(\.report.delegationID))]
        })?.first ?? Set(pendingReports().map(\.report.delegationID))
    }

    /// Reports have immutable unique filenames. This compares immediately before removal; an
    /// uncoordinated replacement racing that removal would require shared writer coordination.
    func acknowledgeReport(_ pending: PendingDelegationReport) throws {
        try requireUnchangedReport(pending)
        try FileManager.default.removeItem(at: directReportURL(pending.id))
    }

    /// A report whose launch/link evidence no longer matches is kept under `quarantine/` instead of being
    /// retried on every cycle; `restoreQuarantinedReport` brings it back once its recipient is provable.
    func quarantineReport(_ pending: PendingDelegationReport) throws {
        try requireUnchangedReport(pending)
        let folder = quarantineDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: directReportURL(pending.id), to: folder.appendingPathComponent(pending.id, isDirectory: false),
        )
    }

    func requireUnchangedReport(_ pending: PendingDelegationReport) throws {
        guard directory.standardizedFileURL.resolvingSymlinksInPath() == pending.directory else {
            throw PendingDelegationReport.Failure.differentInbox
        }
        let url = try directReportURL(pending.id)
        guard try Data(contentsOf: url) == pending.data else { throw PendingDelegationReport.Failure.changed }
    }

    /// A missing or replaced inbox or an unreadable entry is unknown, never proof of acknowledgement.
    /// Immutable unique basenames are not reused; concurrent replacement needs shared writer
    /// coordination. One `lstat` of the exact name, not a listing of the whole folder per name
    /// (perf 2016 Rang 2: ~12,000 files, ~32 ms each); any entry under that name, even a dangling
    /// link or one differing only in case, counts as present.
    func requireReportAbsent(named name: String) throws {
        try validateReportName(name)
        let folder = try Self.directoryIdentity(directory.path)
        let path = directory.appendingPathComponent(name, isDirectory: false).path
        var entry = stat()
        let result = lstat(path, &entry)
        let code = errno
        if result == 0 {
            throw PendingDelegationReport.Failure.changed
        }
        guard code == ENOENT else { throw CocoaError(.fileReadUnknown) }
        // The folder itself must still be the one checked: a removed inbox proves nothing.
        guard try Self.directoryIdentity(directory.path) == folder else { throw CocoaError(.fileReadUnknown) }
    }

    private static func directoryIdentity(_ path: String) throws -> [UInt64] {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return [UInt64(UInt32(bitPattern: info.st_dev)), info.st_ino]
    }

    private func directReportURL(_ name: String) throws -> URL {
        try validateReportName(name)
        let url = directory.appendingPathComponent(name, isDirectory: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw PendingDelegationReport.Failure.invalidFile
        }
        return url
    }

    /// Only report files: the shared folder holds thousands of other receipts (4 835 files for 67
    /// reports in the field), and each pass built a path for every one of them (TC#89). The cache
    /// stores report paths only, so retaining by report names keeps exactly the same entries.
    internal static func reportNames(_ names: [String]) -> [String] {
        names.filter { $0.hasPrefix("report-") && $0.hasSuffix(".json") }
    }

    private func validateReportName(_ name: String) throws {
        guard name.hasPrefix("report-"), name.hasSuffix(".json"),
              name.utf8.count <= 255, !name.contains("/"), !name.contains("\0") else {
            throw PendingDelegationReport.Failure.invalidFile
        }
    }
}

/// Decoded reports by file, kept while size and modification date stay the same. Undeliverable
/// reports stay pending for hours and every caller re-read and decoded all of them (1697: 39 files,
/// ~2 % app CPU at rest). `requireUnchangedReport` still compares the bytes before any removal.
/// Entries of removed files are dropped on the next listing of their folder.
final class PendingReportCache: @unchecked Sendable {
    struct Stamp: Equatable {
        let size: Int
        let modifiedAt: Date
    }

    static let shared = PendingReportCache()
    private let lock = NSLock()
    private var entries: [String: (stamp: Stamp, report: PendingDelegationReport)] = [:]

    static func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modifiedAt = attributes[.modificationDate] as? Date else { return nil }
        return Stamp(size: size, modifiedAt: modifiedAt)
    }

    func report(_ path: String, stamp: Stamp) -> PendingDelegationReport? {
        lock.withLock { entries[path].flatMap { $0.stamp == stamp ? $0.report : nil } }
    }

    func store(_ report: PendingDelegationReport, path: String, stamp: Stamp) {
        lock.withLock { entries[path] = (stamp, report) }
    }

    /// Keeps other folders' entries and this folder's listed files; one pass per listing.
    /// `sibling` is any path in the folder, derived like the stored keys.
    func retain(_ listed: Set<String>, folder sibling: String) {
        let folder = (sibling as NSString).deletingLastPathComponent
        lock.withLock {
            entries = entries.filter {
                listed.contains($0.key) || ($0.key as NSString).deletingLastPathComponent != folder
            }
        }
    }
}
