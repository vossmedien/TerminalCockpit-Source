import CloudKit
import CompanionAPI
import CompanionSecurity
import Foundation

/// Binds the existing confirmed pair/epoch to the real record route. Never selects a peer from a packet.
/// A decoded command still needs the existing durable ledger and fresh Root effect authorization.
public struct CloudKitCompanionSecureCodec: Sendable {
    private let authority: CompanionChannelAuthority
    private let pairID: UUID
    private let outgoing: CompanionSecureDirection
    private let clock: @Sendable () -> Date
    private let restrictHistoryToPair: Bool

    public init(
        authority: CompanionChannelAuthority, pairID: UUID, role: CompanionPairingKeys.Role,
        restrictHistoryToPair: Bool = false,
        clock: @escaping @Sendable () -> Date = { Date() },
    ) {
        self.authority = authority
        self.pairID = pairID
        outgoing = role == .mac ? .macToPhone : .phoneToMac
        self.clock = clock
        self.restrictHistoryToPair = restrictHistoryToPair
    }

    public var protection: CloudKitCompanionProtection {
        CloudKitCompanionProtection(
            seal: { try seal($0, context: $1) }, open: { try open($0, context: $1) },
            validateMutation: {
                let grant = try authority.grant(pairID: pairID, direction: outgoing)
                try authority.validate(grant)
            },
        )
    }

    private var incoming: CompanionSecureDirection {
        outgoing == .macToPhone ? .phoneToMac : .macToPhone
    }

    private func seal(_ data: Data, context: CloudKitCompanionRecordContext) throws -> Data {
        let route = try Self.route(context, direction: outgoing)
        let lifetime = try CloudKitCompanionPayloadLifetime.read(data, context: context)
        let now = try CloudKitCompanionPayloadLifetime.milliseconds(clock())
        guard lifetime.issued <= now || lifetime.issued - now <= 60000,
              now <= lifetime.expires else { throw CompanionSecurityFailure.expired }
        let grant = try authority.grant(pairID: pairID, direction: outgoing)
        let header = try CompanionSecureHeader(
            peer: grant.peer, route: route, requestID: lifetime.requestID,
            issuedAtMilliseconds: lifetime.issued, expiresAtMilliseconds: lifetime.expires,
            updatedAtMilliseconds: CloudKitCompanionPayloadLifetime.milliseconds(context.updatedAt),
        )
        let packet = try CompanionSecureEnvelope.seal(data, header: header, peer: grant.peer)
        try authority.validate(grant)
        return packet
    }

    private func open(_ packet: Data, context: CloudKitCompanionRecordContext) throws
        -> CloudKitCompanionProtection.Opened {
        let route = try Self.route(context, direction: incoming)
        let updated = try CloudKitCompanionPayloadLifetime.milliseconds(context.updatedAt)
        let now = try CloudKitCompanionPayloadLifetime.milliseconds(clock())
        let isRequest = context.kind == CompanionItemKind.command.rawValue
            || context.kind == CompanionItemKind.voiceRequest.rawValue
        let opened: CompanionAuthenticatedPayload
        var requestGrant: CompanionChannelGrant?
        if isRequest {
            let grant = try authority.grant(pairID: pairID, direction: incoming)
            opened = try CompanionSecureEnvelope.open(
                packet, peer: grant.peer, expectedRoute: route, expectedUpdatedAtMilliseconds: updated,
                nowMilliseconds: now, maximumValidityMilliseconds: 300_000,
            )
            requestGrant = grant
        } else {
            opened = try openHistory(packet, context: context, route: route, updated: updated, now: now)
        }
        let result = try Self.authenticated(opened, context: context, generation: requestGrant?.generation)
        if let requestGrant {
            try authority.validate(requestGrant)
        }
        return result
    }

    /// NSE receives only current incoming decryption; mutation and sealing fail closed.
    /// Same macToPhone key/recipient, not a cryptographically separate notification-only channel.
    public static func notificationProtection(
        capability: CompanionNotificationReadCapability, clock: @escaping @Sendable () -> Date = { Date() },
    ) -> CloudKitCompanionProtection {
        .init(
            seal: { _, _ in throw CompanionPairingFailure.pairingRequired },
            open: { packet, context in
                guard context.kind == CompanionItemKind.question.rawValue
                    || context.kind == CompanionItemKind.milestone.rawValue else {
                    throw CloudKitCompanionProtection.Failure.invalidRecord
                }
                let route = try Self.route(context, direction: .macToPhone)
                let opened = try capability.open(
                    packet, expectedRoute: route,
                    expectedUpdatedAtMilliseconds: CloudKitCompanionPayloadLifetime.milliseconds(context.updatedAt),
                    nowMilliseconds: CloudKitCompanionPayloadLifetime.milliseconds(clock()),
                    maximumValidityMilliseconds: .max,
                )
                let result = try Self.authenticated(opened, context: context, generation: capability.generation)
                try capability.validate()
                return result
            },
        )
    }

    private static func authenticated(
        _ opened: CompanionAuthenticatedPayload, context: CloudKitCompanionRecordContext, generation: UInt64?,
    ) throws -> CloudKitCompanionProtection.Opened {
        let lifetime: CloudKitCompanionPayloadLifetime
        do {
            lifetime = try CloudKitCompanionPayloadLifetime.read(opened.bytes, context: context)
        } catch is DecodingError {
            // Only authenticated packet JSON is record-local. Registry decoding must still stop the read.
            throw CloudKitCompanionProtection.Failure.invalidProtectedPacket
        }
        guard opened.header.requestID == lifetime.requestID,
              opened.header.issuedAtMilliseconds == lifetime.issued,
              opened.header.expiresAtMilliseconds == lifetime.expires else {
            throw CloudKitCompanionProtection.Failure.invalidProtectedPacket
        }
        let header = opened.header
        return try .init(payload: opened.bytes, authentication: .init(
            pairID: header.pairID, epoch: header.epoch, senderID: header.senderID, recipientID: header.recipientID,
            requestID: header.requestID, payloadDigest: opened.payloadDigest, authorityGeneration: generation,
        ))
    }

    private func openHistory(
        _ packet: Data, context: CloudKitCompanionRecordContext, route: CompanionSecureRoute,
        updated: UInt64, now: UInt64,
    ) throws -> CompanionAuthenticatedPayload {
        // Only locally persisted, mutually confirmed pairs may read retained history. An old
        // packet never selects a peer or gains current request/writer authority after re-pairing.
        let registry = try authority.snapshot()
        let role: UInt8 = outgoing == .macToPhone ? 1 : 2
        let pairs = registry.pairs.filter {
            $0.localRole == role && $0.localConfirmed && $0.peerConfirmed && $0.status != .pending
                && (!restrictHistoryToPair || $0.pairID == pairID)
        }.sorted { left, right in
            if left.pairID == pairID {
                return right.pairID != pairID
            }
            return false
        }
        var failure: any Error = CompanionPairingFailure.pairingRequired
        for pair in pairs {
            let directions: [CompanionSecureDirection] = context.kind == "voiceConversation"
                ? [incoming, outgoing] : [incoming]
            for direction in directions {
                do {
                    return try authority.openHistory(
                        packet, pairID: pair.pairID, direction: direction, expectedRoute: route,
                        expectedUpdatedAtMilliseconds: updated, nowMilliseconds: now,
                        maximumValidityMilliseconds: .max,
                    )
                } catch { failure = error }
            }
        }
        throw failure
    }

    private static func route(
        _ context: CloudKitCompanionRecordContext, direction: CompanionSecureDirection,
    ) throws -> CompanionSecureRoute {
        if context.kind == "voiceConversation" {
            guard context.itemID == "current", context.zoneName == CompanionZone.state.rawValue else {
                throw CloudKitCompanionProtection.Failure.invalidRecord
            }
        } else {
            guard let kind = CompanionItemKind(rawValue: context.kind),
                  context.zoneName == kind.zone.rawValue
                  || (kind == .heartbeat && context.zoneName == CloudKitCompanionTransport.pulseZoneName),
                  (kind.zone == .phone) == (direction == .phoneToMac) else {
                throw CloudKitCompanionProtection.Failure.invalidRecord
            }
        }
        guard context.zoneOwner == CKCurrentUserDefaultName,
              let version = UInt16(exactly: context.contentVersion) else {
            throw CloudKitCompanionProtection.Failure.invalidRecord
        }
        let route = try CompanionSecureRoute(
            kind: context.kind, itemID: context.itemID, zoneName: context.zoneName,
            zoneOwner: context.zoneOwner, contentVersion: version,
        )
        try route.validate(recordName: context.recordName)
        return route
    }
}
