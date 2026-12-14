import CoreDomain
import CryptoKit
import Foundation
import ProjectFeature

/// The app's durable "these exact bytes were bound" note for a delegation without a receipt. The
/// receipt is that boundary where it exists; a lead's worker link has none, so the mark stands in
/// for it: the report writer may not replace bytes the app already started delivering, and a later
/// report for the same delegation is not a second result.
public struct BoundDelegationReport: Codable, Equatable, Sendable {
    public let delegationID: String
    /// The exact report file that was bound.
    public let fileName: String
    /// `DelegationReportBody.digest` of the bound bytes; the text itself is not copied.
    public let bodyDigest: String
    public let boundAt: Date

    static func name(_ id: String) -> String {
        "bound-report-\(id).json"
    }
}

/// The semantic body of a report, as `DelegationReportTools.sameBody` compares it; never the text.
public enum DelegationReportBody {
    public static func digest(_ report: DelegationReport) -> String {
        let fields = [
            report.delegationID,
            (report.outcome ?? .success).rawValue,
            lengthPrefixed(report.summary),
            report.path.map(lengthPrefixed) ?? "-",
            report.nextStep.map(lengthPrefixed) ?? "-",
            (report.hints ?? []).map(lengthPrefixed).joined(separator: "|"),
        ] + (report.completesTicket.map { ["completes:\($0)"] } ?? []) // Absent: old digests stay valid.
        let bytes = Data(fields.joined(separator: "\u{1F}").utf8)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func lengthPrefixed(_ text: String) -> String {
        "\(text.utf8.count):\(text)"
    }
}

public extension DelegationReport {
    /// The same body under the delegation's canonical ID; a caller's other casing is only an alias.
    func withDelegationID(_ id: String) -> DelegationReport {
        DelegationReport(
            delegationID: id, summary: summary, outcome: outcome, path: path, nextStep: nextStep,
            hints: hints, ticketResults: ticketResults, completesTicket: completesTicket, createdAt: createdAt,
        )
    }
}

public extension DelegationInbox {
    /// The bound mark of a delegation without a receipt; nil while the app has not taken a report.
    func boundReport(id: String) -> BoundDelegationReport? {
        guard ExternalDelegationReceipt.isValidID(id) else { return nil }
        let file = directory.appending(path: BoundDelegationReport.name(id))
        guard let data = try? Data(contentsOf: file) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let mark = try? decoder.decode(BoundDelegationReport.self, from: data),
              mark.delegationID == id, mark.bodyDigest.count == 64
        else { return nil }
        return mark
    }
}

extension DelegationInbox {
    /// Written only under the report writer lock, by the binding side.
    func writeBoundReport(_ pending: PendingDelegationReport, now: Date = Date()) throws {
        let report = pending.report
        guard ExternalDelegationReceipt.isValidID(report.delegationID) else {
            throw PendingDelegationReport.Failure.invalidFile
        }
        try write(
            BoundDelegationReport(
                delegationID: report.delegationID, fileName: pending.id,
                bodyDigest: DelegationReportBody.digest(report), boundAt: now,
            ),
            name: BoundDelegationReport.name(report.delegationID),
        )
    }
}
