import CloudKit
import CompanionAPI
import Foundation

/// One sealed record as iCloud holds it, on its way through the direct lane (ADR 0064, point 8).
/// Nothing here is opened or trusted: the receiver rebuilds the record and reads it through the same
/// checks as a record from iCloud, which refuse a packet for another route, time or pair.
struct CompanionLanePacket: Codable, Equatable {
    var zone: String
    var name: String
    var kind: String
    /// Bit pattern of the record time: the seal covers the time, so it must arrive unrounded.
    var time: String
    var sealed: Data

    enum CodingKeys: String, CodingKey {
        case zone = "z", name = "n", kind = "k", time = "u", sealed = "p"
    }
}

/// A frame as read: its packets and, from senders since TC#57/#60, their numbers and the cursors it
/// carries. Older senders leave the numbers out; older readers ignore them.
struct CompanionLaneContents: Equatable {
    var packets: [CompanionLanePacket]
    /// The sender's run and the numbers of the first and last packet. An answer leaves out older
    /// versions of a record, so its numbers may skip; an empty answer has `last` one below `first`.
    var epoch: String?
    var first: UInt64?
    var last: UInt64?
    /// The cursor this frame answers.
    var answering: CompanionLaneCursor?
    /// The reader asks to catch up from this cursor.
    var asking: CompanionLaneCursor?
}

enum CompanionLaneFrame {
    private struct Body: Codable {
        var version: Int
        var items: [CompanionLanePacket]
        var epoch: String?
        var first: UInt64?
        var last: UInt64?
        var answering: CompanionLaneCursor?
        var asking: CompanionLaneCursor?

        enum CodingKeys: String, CodingKey {
            case version = "v", items, epoch = "e", first = "s", last = "l", answering = "b", asking = "r"
        }
    }

    static let version = 1
    /// A larger record stays with iCloud alone. Ceiling: one frame must fit the relay's 720 000 characters.
    static let maximumSealedBytes = 256 * 1024
    static let maximumFrameBytes = 480 * 1024
    /// The relay's own limit for a frame's text (`COMPANION_MAX_CHARS`).
    static let maximumFrameCharacters = 720_000
    static let maximumPackets = 256
    private static let sealedPrefix = Data("TCPSEC01".utf8)

    /// Sealed records as frames, in order; a record over the limit is left out.
    static func frames(_ records: [CKRecord]) -> [String] {
        frames(records.compactMap(packet))
    }

    static func frames(_ packets: [CompanionLanePacket]) -> [String] {
        batches(packets).compactMap { text(Body(version: version, items: $0)) }
    }

    /// Numbered packets of one run, in order. An answer to a reader's cursor says so (`answering`); an
    /// answer with nothing to catch up names the next number, so the reader knows it holds everything.
    static func frames(
        _ entries: [CompanionLaneJournal.Entry], epoch: String, next: UInt64, answering: CompanionLaneCursor? = nil,
    ) -> [String] {
        guard !entries.isEmpty else {
            return answering == nil ? [] : text(Body(
                version: version, items: [], epoch: epoch, first: next, last: next - 1, answering: answering,
            )).map { [$0] } ?? []
        }
        // The frames of one answer cover one range without holes: a later frame starts right after the
        // one before, so the reader takes it as contiguous although older versions were left out.
        var offset = 0, first = entries[0].sequence
        return batches(entries.map(\.packet)).compactMap { batch in
            let last = entries[offset + batch.count - 1].sequence
            let frame = text(Body(
                version: version, items: batch, epoch: epoch, first: first, last: last, answering: answering,
            ))
            offset += batch.count
            first = last + 1
            return frame
        }
    }

    /// A reader's question: everything after this cursor, please.
    static func asking(from cursor: CompanionLaneCursor) -> String? {
        text(Body(version: version, items: [], asking: cursor))
    }

    /// The packets of a frame; anything malformed or of another version gives none.
    static func packets(_ frame: String) -> [CompanionLanePacket] {
        contents(frame)?.packets ?? []
    }

    /// The whole frame; anything malformed, of another version or with impossible numbers gives nil.
    static func contents(_ frame: String) -> CompanionLaneContents? {
        guard let body = try? JSONDecoder().decode(Body.self, from: Data(frame.utf8)), body.version == version,
              body.items.count <= maximumPackets else { return nil }
        // Numbers start at 1, run forward and stay far from overflowing; an epoch is a short word.
        let numbered = switch (body.epoch, body.first, body.last) {
        case (nil, nil, nil): true
        case let (_?, first?, last?):
            first >= 1 && first < UInt64(Int64.max) && last < UInt64(Int64.max) && first <= last + 1
                && last + 1 - first >= UInt64(body.items.count)
        default: false
        }
        let named = [body.epoch, body.answering?.epoch, body.asking?.epoch].allSatisfy { ($0?.utf8.count ?? 0) <= 64 }
        guard numbered, named else { return nil }
        return CompanionLaneContents(
            packets: body.items, epoch: body.epoch, first: body.first, last: body.last, answering: body.answering,
            asking: body.asking,
        )
    }

    private static func batches(_ packets: [CompanionLanePacket]) -> [[CompanionLanePacket]] {
        var batches: [[CompanionLanePacket]] = []
        var batch: [CompanionLanePacket] = []
        var bytes = 0
        for packet in packets {
            if !batch.isEmpty, bytes + packet.sealed.count > maximumFrameBytes || batch.count == maximumPackets {
                batches.append(batch)
                batch = []
                bytes = 0
            }
            batch.append(packet)
            bytes += packet.sealed.count
        }
        return batches + (batch.isEmpty ? [] : [batch])
    }

    static func packet(_ record: CKRecord) -> CompanionLanePacket? {
        guard record["schemaVersion"] as? Int == CompanionSchema.protectedRecordVersion,
              let kind = record["kind"] as? String, let updatedAt = record["updatedAt"] as? Date,
              let sealed = record.encryptedValues["payload"] as? Data, sealed.count <= maximumSealedBytes
        else { return nil }
        return CompanionLanePacket(
            zone: record.recordID.zoneID.zoneName, name: record.recordID.recordName, kind: kind,
            time: String(updatedAt.timeIntervalSince1970.bitPattern), sealed: sealed,
        )
    }

    /// The record a packet stands for, in this user's own zone. Only sealed content passes: the
    /// unsealed form older versions wrote exists in iCloud alone.
    static func record(_ packet: CompanionLanePacket) -> CKRecord? {
        guard zone(packet.zone) != nil, let bits = UInt64(packet.time),
              packet.sealed.count <= maximumSealedBytes, packet.sealed.starts(with: sealedPrefix) else { return nil }
        let seconds = Double(bitPattern: bits)
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let id = CKRecord.ID(recordName: packet.name, zoneID: CKRecordZone.ID(zoneName: packet.zone))
        let record = CKRecord(recordType: CompanionSchema.recordType, recordID: id)
        record["kind"] = packet.kind as CKRecordValue
        record["schemaVersion"] = CompanionSchema.protectedRecordVersion as CKRecordValue
        record["updatedAt"] = Date(timeIntervalSince1970: seconds) as CKRecordValue
        record.encryptedValues["payload"] = packet.sealed as CKRecordValue
        return record
    }

    /// The zone a caller reads a record's zone with; the heartbeat's own zone is read with the state zone.
    static func zone(_ name: String) -> CompanionZone? {
        name == CloudKitCompanionTransport.pulseZoneName ? .state : CompanionZone(rawValue: name)
    }

    private static func text(_ body: Body) -> String? {
        (try? JSONEncoder().encode(body)).flatMap { String(bytes: $0, encoding: .utf8) }
    }
}
