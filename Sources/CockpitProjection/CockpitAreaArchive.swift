import Foundation

/// Where the last snapshot of each area survives a restart (ADR 0062 point 7). The app keeps one
/// file per area in its state folder; tests keep them in memory.
public protocol CockpitAreaSnapshotStoring: Sendable {
    func load(_ area: CockpitArea) -> Data?
    func save(_ data: Data, for area: CockpitArea)
}

/// Encodes an area's snapshot into a versioned envelope and reads it back. An area whose rows are not
/// codable maps them to a codable record; a record that does not map back is left out.
public struct CockpitAreaArchive<Row: CockpitAreaRow>: Sendable {
    public static var version: Int {
        1
    }

    /// An older snapshot is no picture of the present any more; the area starts empty instead.
    public static var maximumAge: TimeInterval {
        24 * 60 * 60
    }

    private let encodeSnapshot: @Sendable (CockpitAreaSnapshot<Row>, Date) -> Data?
    private let decodeSnapshot: @Sendable (Data, CockpitArea, Date) -> CockpitAreaSnapshot<Row>?

    public static func records<Record: Codable & Sendable>(
        _ record: @escaping @Sendable (Row) -> Record?,
        row: @escaping @Sendable (Record) -> Row?,
    ) -> Self {
        Self(
            encodeSnapshot: { snapshot, now in
                let envelope = Envelope(
                    version: version, area: snapshot.area, epoch: snapshot.epoch, sequence: snapshot.sequence,
                    savedAt: now, rows: snapshot.rows.compactMap(record),
                )
                return try? JSONEncoder().encode(envelope)
            },
            decodeSnapshot: { data, area, now in
                guard let envelope = try? JSONDecoder().decode(Envelope<Record>.self, from: data),
                      envelope.version == version, envelope.area == area,
                      now >= envelope.savedAt, now.timeIntervalSince(envelope.savedAt) <= maximumAge
                else { return nil }
                return .init(
                    area: area, epoch: envelope.epoch, sequence: envelope.sequence,
                    rows: envelope.rows.compactMap(row), restored: true,
                )
            },
        )
    }

    public func encode(_ snapshot: CockpitAreaSnapshot<Row>, now: Date) -> Data? {
        encodeSnapshot(snapshot, now)
    }

    /// The archived snapshot of `area`, or nil for another version, another area, unreadable content
    /// or an envelope older than `maximumAge` (or dated in the future).
    public func decode(_ data: Data, area: CockpitArea, now: Date) -> CockpitAreaSnapshot<Row>? {
        decodeSnapshot(data, area, now)
    }
}

public extension CockpitAreaArchive where Row: Codable {
    /// Rows that are codable themselves.
    static var rows: Self {
        records {
            $0
        } row: {
            $0
        }
    }
}

private struct Envelope<Record: Codable>: Codable {
    let version: Int
    let area: CockpitArea
    let epoch: UUID
    let sequence: UInt64
    let savedAt: Date
    let rows: [Record]
}
