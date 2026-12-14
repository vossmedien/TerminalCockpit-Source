import CompanionAPI
import Foundation

/// Command time/identity projection only, decoded after AEAD on reads. Does not parse tools or dispatch.
struct CloudKitCompanionPayloadLifetime: Equatable {
    let requestID: UUID?
    let issued: UInt64
    let expires: UInt64
    let maximumValidity: UInt64

    private struct CommandTime: Decodable {
        let commandID: UUID
        let createdAt: Date
        let expiresAt: Date
    }

    private struct VoiceTime: Decodable {
        struct Request: Decodable { let id: UUID }
        let request: Request
        let createdAt: Date
        let expiresAt: Date
    }

    static func read(_ data: Data, context: CloudKitCompanionRecordContext) throws -> Self {
        guard data.count <= CompanionEnvelope.maximumPayloadBytes else {
            throw CloudKitCompanionProtection.Failure.oversized
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        switch context.kind {
        case CompanionItemKind.command.rawValue:
            let command = try decoder.decode(CommandTime.self, from: data)
            return try request(
                command.commandID,
                issued: command.createdAt,
                expires: command.expiresAt,
                context: context,
            )
        case CompanionItemKind.voiceRequest.rawValue:
            let voice = try decoder.decode(VoiceTime.self, from: data)
            return try request(voice.request.id, issued: voice.createdAt, expires: voice.expiresAt, context: context)
        default:
            // Authenticated history remains readable; live freshness comes from existing heartbeat/feature rules.
            return try Self(
                requestID: nil,
                issued: milliseconds(context.updatedAt),
                expires: .max,
                maximumValidity: .max,
            )
        }
    }

    private static func request(
        _ id: UUID, issued: Date, expires: Date, context: CloudKitCompanionRecordContext,
    ) throws -> Self {
        let start = try milliseconds(issued)
        let end = try milliseconds(expires)
        guard id.uuidString == context.itemID, end >= start, end - start <= 300_000 else {
            throw CloudKitCompanionProtection.Failure.invalidProtectedPacket
        }
        return Self(requestID: id, issued: start, expires: end, maximumValidity: 300_000)
    }

    static func milliseconds(_ date: Date) throws -> UInt64 {
        let value = date.timeIntervalSince1970 * 1000
        guard value.isFinite, value >= 0, value < Double(UInt64.max) else {
            throw CloudKitCompanionProtection.Failure.invalidRecord
        }
        return UInt64(value.rounded(.down))
    }
}
