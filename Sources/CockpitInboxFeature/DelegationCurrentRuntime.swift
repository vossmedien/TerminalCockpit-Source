import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// What `cockpit_delegation_status` adds to a receipt: the worker tile's runtime now. The receipt keeps
/// the launch (account, provider, model, conversation); after a limit failover or runtime switch on the
/// same tile this names the effective ones and why they changed (165954ca, 26.10.2026).
public struct DelegationCurrentRuntime: Codable, Equatable, Sendable {
    public var sessionID: String
    public var accountID: String?
    public var provider: String
    public var model: String?
    public var threadID: String?
    /// Account or conversation differ from the launch.
    public var switched: Bool
    /// Why, when switched: the recorded switch reason, or that no switch of this tile is recorded (notes
    /// naming the delegation are then refused).
    public var reason: String?

    public init?(receipt: ExternalDelegationReceipt, entries: [SessionInsightEntry]) {
        guard let session = receipt.sessionID?.lowercased(),
              let entry = entries.first(where: { $0.id.lowercased() == session }) else { return nil }
        sessionID = entry.id
        accountID = entry.accountID
        provider = entry.provider
        model = entry.model
        threadID = entry.nativeThreadID
        switched = receipt.threadID.map { $0 != entry.nativeThreadID } == true
            || receipt.accountID.map { $0.lowercased() != entry.accountID?.lowercased() } == true
        guard switched else { return }
        if let launched = receipt.threadID, launched != entry.nativeThreadID {
            let prior = entry.priorBindings?.last { prior in
                prior.threadID == launched
                    && receipt.accountID.map { prior.accountID.lowercased() == $0.lowercased() } ?? true
            }
            reason = prior.map {
                $0.reason ?? "Laufzeitwechsel durch das Cockpit auf derselben Session"
            } ?? "Kein aufgezeichneter Wechsel dieser Session; die Konversation weicht vom Start ab."
        } else {
            reason = "Kontowechsel durch das Cockpit in derselben Konversation"
        }
    }
}
