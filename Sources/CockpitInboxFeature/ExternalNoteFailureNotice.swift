import CoreDomain
import Foundation

/// One sender-visible inbox failure notice when an external or peer `cockpit_note` reaches a
/// terminal `.failed` state (TC#248). One entry per note, never merged, and never carrying the raw
/// note text so project or customer contents stay out of inbox notices (`PRIVACY_AND_LOCAL_DATA.md`).
public struct ExternalNoteFailureNotice: Equatable, Sendable {
    public static let eventPrefix = "external-note-failed|"

    public let eventID: String
    public let projectID: ProjectID?
    public let senderSessionID: SessionID?
    public let senderLabel: String
    public let title: String
    public let body: String
    public let createdAt: Date

    public init(
        eventID: String,
        projectID: ProjectID? = nil,
        senderSessionID: SessionID?,
        senderLabel: String,
        title: String,
        body: String,
        createdAt: Date,
    ) {
        self.eventID = eventID
        self.projectID = projectID
        self.senderSessionID = senderSessionID
        self.senderLabel = senderLabel
        self.title = title
        self.body = body
        self.createdAt = createdAt
    }

    /// Builds the notice only for a terminal `.failed` receipt; delivered, waiting or uncertain
    /// receipts return `nil` so successful notes never create a failure entry.
    public static func make(
        receipt: OrchestratorMessageReceipt,
        reason: String,
        resolveSession: (UUID) -> (projectID: ProjectID, label: String)? = { _ in nil },
        now: Date = Date(),
    ) -> Self? {
        guard receipt.phase == .failed else { return nil }
        let cleanReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveReason = cleanReason.isEmpty ? (receipt.error ?? "NOTE_REJECTED") : cleanReason
        // An expired delivery window cannot be rescued by the user; do not create an open inbox failure (TC#320).
        guard !effectiveReason.contains("NOTE_DELIVERY_EXPIRED") else { return nil }
        let caller = receipt.request.caller
        let senderUUID = caller.isManaged ? UUID(uuidString: caller.sessionID) : nil
        let sender = senderUUID.flatMap(resolveSession)
        let targetRaw = (try? ExternalSessionNote.decode(receipt.request))?.targetSessionID
        let target = targetRaw.flatMap(UUID.init(uuidString:)).flatMap(resolveSession)
        let effectiveSender = normalizedLabel(sender?.label) ?? caller.sessionID
        let effectiveTarget = normalizedLabel(target?.label)
            ?? targetRaw.map { String($0.prefix(8)).uppercased() }
            ?? "Ziel"
        let title = "Notiz fehlgeschlagen · \(effectiveTarget)"
        let body = """
        Die Notiz (\(receipt.request.id)) wurde endgültig abgelehnt.

        Grund: \(effectiveReason)
        Absender: \(effectiveSender)
        Ziel: \(effectiveTarget)
        """
        return Self(
            eventID: eventPrefix + receipt.request.id,
            projectID: sender?.projectID ?? target?.projectID,
            senderSessionID: senderUUID.map(SessionID.init(rawValue:)),
            senderLabel: effectiveSender,
            title: title,
            body: body,
            createdAt: now,
        )
    }

    private static func normalizedLabel(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
