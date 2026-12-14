import Foundation

/// The one CloudKit record type both devices exchange (ADR 0022). Only `kind`, `schemaVersion`
/// and `updatedAt` are plain fields; everything else travels in the encrypted JSON `payload`, so
/// new content kinds never need another production schema deployment.
public enum CompanionSchema {
    public static let containerID = "iCloud.de.exampleorg.TerminalCockpit"
    public static let recordType = "CompanionItem"
    public static let version = 1
    /// Outer CloudKit version for an application-authenticated packet; decoded JSON remains v1.
    public static let protectedRecordVersion = 2
}

/// Who writes into a zone and how the other device learns about it.
public enum CompanionZone: String, CaseIterable, Sendable {
    /// Mac-owned state (heartbeat, sessions, orchestrator, chat); silent refresh only.
    case state = "CompanionState"
    /// Mac-owned items that need the user (open questions); visible push on the iPhone.
    case alerts = "CompanionAlerts"
    /// iPhone-owned commands and the phone's presence lease; silent push plus polling on the Mac.
    case phone = "CompanionPhone"
    /// Mac-owned receipts of iPhone commands (`CompanionDeliveryReceipt`), apart from the busy state
    /// zone so a silent push here stays within the phone's background budget (TC#59, ADR 0022).
    case receipts = "CompanionReceipts"
}

public enum CompanionItemKind: String, Codable, CaseIterable, Sendable {
    case heartbeat
    case session
    case orchestrator
    case question
    case inbox
    case chat
    case command
    case commandResult
    case voiceRequest
    case voiceReply
    /// A session reached a point worth a push, without a question: its list is done.
    case milestone
    /// The iPhone is in front of the user (`CompanionPhonePresence`).
    case phonePresence
    /// What became of one iPhone command (`CompanionDeliveryReceipt`).
    case deliveryReceipt

    public var zone: CompanionZone {
        switch self {
        case .heartbeat, .session, .orchestrator, .chat, .commandResult, .voiceReply, .inbox: .state
        case .question, .milestone: .alerts
        case .command, .voiceRequest, .phonePresence: .phone
        case .deliveryReceipt: .receipts
        }
    }
}

/// Supplied only after the transport's authenticated decoder succeeds. Not an execution grant.
public struct CompanionPayloadAuthentication: Equatable, Sendable {
    public let pairID: UUID
    public let epoch: UInt64
    public let senderID: UUID
    public let recipientID: UUID
    public let requestID: UUID?
    public let payloadDigest: Data
    /// Local authority generation at authenticated request read; not a field supplied by the peer.
    public let authorityGeneration: UInt64?

    public init(
        pairID: UUID, epoch: UInt64, senderID: UUID, recipientID: UUID, requestID: UUID?, payloadDigest: Data,
        authorityGeneration: UInt64? = nil,
    ) throws {
        guard epoch > 0, senderID != recipientID, payloadDigest.count == 32,
              authorityGeneration.map({ $0 > 0 }) ?? true else {
            throw CompanionEnvelopeFailure.invalidIdentity
        }
        self.pairID = pairID
        self.epoch = epoch
        self.senderID = senderID
        self.recipientID = recipientID
        self.requestID = requestID
        self.payloadDigest = payloadDigest
        self.authorityGeneration = authorityGeneration
    }
}

public enum CompanionPayloadOrigin: Equatable, Sendable {
    case locallyEncoded
    case legacyRecord
    case authenticated(CompanionPayloadAuthentication)
}

public enum CompanionEnvelopeFailure: Error, Sendable {
    case invalidIdentity, oversized
}

/// A decoded item as stored: identity plus the plain fields and the still-encoded payload.
public struct CompanionEnvelope: Equatable, Sendable {
    public static let maximumPayloadBytes = 900_000
    public let kind: CompanionItemKind
    public let id: String
    public let schemaVersion: Int
    public let updatedAt: Date
    public let payload: Data
    public let origin: CompanionPayloadOrigin

    public init(
        kind: CompanionItemKind, id: String, schemaVersion: Int, updatedAt: Date, payload: Data,
        origin: CompanionPayloadOrigin = .legacyRecord,
    ) {
        self.kind = kind
        self.id = id
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.payload = payload
        self.origin = origin
    }

    /// Stable record name: one record per item, so a new snapshot replaces the previous one.
    public var recordName: String {
        "\(kind.rawValue).\(id)"
    }

    public var hasValidIdentity: Bool {
        !id.isEmpty && id.utf8.count <= 512 && id == id.trimmingCharacters(in: .whitespacesAndNewlines)
            && !id.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    public static func encode(_ item: some CompanionItem, updatedAt: Date = Date()) throws -> CompanionEnvelope {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = .sortedKeys
        let envelope = try CompanionEnvelope(
            kind: type(of: item).kind, id: item.itemID, schemaVersion: CompanionSchema.version,
            updatedAt: updatedAt, payload: encoder.encode(item), origin: .locallyEncoded,
        )
        guard envelope.hasValidIdentity else { throw CompanionEnvelopeFailure.invalidIdentity }
        guard envelope.payload.count <= maximumPayloadBytes else { throw CompanionEnvelopeFailure.oversized }
        return envelope
    }

    /// Preserve supported old history, but never treat a legacy remote command as authenticated.
    public func decode<Item: CompanionItem>(_: Item.Type) throws -> Item? {
        guard kind == Item.kind, schemaVersion == CompanionSchema.version, hasValidIdentity,
              payload.count <= Self.maximumPayloadBytes else { return nil }
        if origin == .legacyRecord, kind == .command || kind == .voiceRequest {
            return nil
        }
        if case let .authenticated(authentication) = origin, kind == .command || kind == .voiceRequest {
            guard let requestID = UUID(uuidString: id), authentication.requestID == requestID else { return nil }
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let item = try decoder.decode(Item.self, from: payload)
        return item.itemID == id ? item : nil
    }
}

public protocol CompanionItem: Codable, Equatable, Sendable {
    static var kind: CompanionItemKind { get }
    var itemID: String { get }
}

/// The iPhone's presence lease, written by the phone into `CompanionPhone` as `phonePresence.current`
/// when it comes to the front or the user starts typing, at most once a minute (TC#59). It grants
/// nothing: it only lets the Mac read the command zone every second and tells it that a receipt
/// needs no notification. The Mac honours at most `maximumLease` from its own read, whatever
/// `expiresAt` says, so a wrong phone clock cannot keep it fast.
public struct CompanionPhonePresence: CompanionItem {
    public static let kind = CompanionItemKind.phonePresence
    public static let recordID = "current"
    public static let maximumLease: TimeInterval = 180

    public enum State: String, Codable, Sendable {
        /// The app is open.
        case foreground
        /// The user is typing a message (focus in a text field).
        case composing
        /// The app left the front: the lease ends now.
        case background
    }

    public let state: State
    public let sentAt: Date
    public let expiresAt: Date

    public init(state: State, sentAt: Date, expiresAt: Date) {
        self.state = state
        self.sentAt = sentAt
        self.expiresAt = expiresAt
    }

    public var itemID: String {
        Self.recordID
    }
}

/// The Mac's receipt for one iPhone command, `deliveryReceipt.<commandID>` in `CompanionReceipts`
/// (TC#59). One record per command, rewritten as it moves on; it carries no words of the command.
/// `macReadAt` and `sessionDeliveredAt` are Mac times for the latency measurement; the full
/// `CompanionCommandResult` stays in the state zone. Removed with that result after `retention`.
public struct CompanionDeliveryReceipt: CompanionItem {
    public static let kind = CompanionItemKind.deliveryReceipt
    public static let retention = CompanionCommandResult.retention

    public enum Stage: String, Codable, Sendable {
        /// The Mac read and admitted it; the session has not taken it yet.
        case read
        /// It waits in the session's input queue (`waitsForFreeInput`).
        case waiting
        /// Handed over to the session, or carried out by the Mac.
        case delivered
        /// Not carried out; `reason` says why.
        case rejected
        /// `alreadyProcessed`: handled before, or its outcome is unclear (it may have run). Never a refusal.
        case unclear
    }

    public let commandID: UUID
    public let stage: Stage
    public let macReadAt: Date
    public let sessionDeliveredAt: Date?
    /// Only with `rejected` and `unclear`.
    public let reason: CompanionCommandResult.Reason?
    public let updatedAt: Date

    public init(
        commandID: UUID, stage: Stage, macReadAt: Date, sessionDeliveredAt: Date? = nil,
        reason: CompanionCommandResult.Reason? = nil, updatedAt: Date,
    ) {
        self.commandID = commandID
        self.stage = stage
        self.macReadAt = macReadAt
        self.sessionDeliveredAt = sessionDeliveredAt
        self.reason = reason
        self.updatedAt = updatedAt
    }

    public var itemID: String {
        commandID.uuidString
    }
}
