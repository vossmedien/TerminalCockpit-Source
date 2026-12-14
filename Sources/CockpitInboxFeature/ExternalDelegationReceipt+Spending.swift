import CoreDomain
import Foundation

public extension ExternalDelegationReceipt {
    /// The operating mode and the one worker profile that applied when this delegation was planned
    /// (SPAR-AC-10). Nil in receipts written before the mode existed and in every delegation of the
    /// everyday mode: absent means `everyday`, so the everyday receipts are the measured baseline.
    struct SpendingRecord: Codable, Equatable, Sendable {
        public var mode: SpendingMode
        /// `provider/model`, as the profile confirmed it; nil when no profile was confirmed.
        public var profile: String?
        /// The project's data class when this delegation was planned (D2); nil in older records.
        public var dataClass: ProjectDataClass?
        /// The user's release for exactly this project, with its timestamp (D2).
        public var dataClassReleasedAt: Date?
        /// A one-off approval that applied to this run, with the user's grant and its use (D4).
        public var escalationReason: String?
        public var escalationGrantedAt: Date?
        public var escalationUsedAt: Date?
        /// When this record was written, so the receipt carries the time of the decision.
        public var recordedAt: Date?

        public init(
            mode: SpendingMode, profile: String? = nil, dataClass: ProjectDataClass? = nil,
            dataClassReleasedAt: Date? = nil, escalationReason: String? = nil,
            escalationGrantedAt: Date? = nil, escalationUsedAt: Date? = nil, recordedAt: Date? = nil,
        ) {
            self.mode = mode
            self.profile = profile
            self.dataClass = dataClass
            self.dataClassReleasedAt = dataClassReleasedAt
            self.escalationReason = escalationReason
            self.escalationGrantedAt = escalationGrantedAt
            self.escalationUsedAt = escalationUsedAt
            self.recordedAt = recordedAt
        }

        public init(
            settings: OrchestrationSettings,
            classification: ProjectDataClassification? = nil,
            now: Date = Date(),
        ) {
            let escalation = settings.spendingEscalation
            self.init(
                mode: settings.effectiveSpendingMode,
                profile: settings.workerProfile.map(Self.profileTitle),
                dataClass: classification?.dataClass,
                dataClassReleasedAt: classification?.releasedAt,
                escalationReason: escalation?.reason,
                escalationGrantedAt: escalation?.grantedAt,
                escalationUsedAt: escalation?.consumedAt ?? escalation?.usedAt,
                recordedAt: now,
            )
        }

        /// `provider/model`, without repeating a provider the model ID already names. One form for the
        /// mode line, the settings and the delegation receipt.
        public static func profileTitle(_ profile: WorkerProfile) -> String {
            // A model ID that already names its provider prefix (`opencode-go/deepseek-v4.1-flash`)
            // is the CLI's own form; prepending the Cockpit provider would make it unusable.
            profile.modelID.contains("/") ? profile.modelID : profile.providerID + "/" + profile.modelID
        }
    }

    /// The mode this delegation ran in; a receipt without a record ran in the everyday mode.
    var spendingMode: SpendingMode {
        spending?.mode ?? .everyday
    }
}

public extension DelegationInbox {
    /// Records the mode and profile a delegation was planned with; the receipt stays the one place.
    /// An unchanged record writes nothing, so the enforcement point can call this on every start.
    @discardableResult
    func noteDelegationSpending(
        id: String, settings: OrchestrationSettings, classification: ProjectDataClassification? = nil,
        now: Date = Date(),
    ) -> Bool {
        guard let receipt = externalReceipt(id: id), receipt.state != .reported else { return false }
        var record = ExternalDelegationReceipt.SpendingRecord(
            settings: settings, classification: classification, now: now,
        )
        // The timestamp of the decision stays that of the first write; only the content is compared.
        if receipt.spending?.mode == record.mode, receipt.spending?.profile == record.profile,
           receipt.spending?.dataClass == record.dataClass,
           receipt.spending?.dataClassReleasedAt == record.dataClassReleasedAt,
           receipt.spending?.escalationReason == record.escalationReason,
           receipt.spending?.escalationUsedAt == record.escalationUsedAt {
            return true
        }
        record.recordedAt = receipt.spending?.recordedAt ?? record.recordedAt
        var changed = receipt
        changed.spending = record
        changed.updatedAt = now
        return (try? save(changed)) != nil
    }
}
