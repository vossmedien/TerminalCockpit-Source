import Foundation

/// Where a reader stands in a sender's lane: the sender's run (`epoch`, new with every start) and the
/// last sequence number it holds without a gap. A reader that knows nothing asks with neither.
struct CompanionLaneCursor: Codable, Equatable {
    var epoch: String?
    var sequence: UInt64

    static let none = CompanionLaneCursor(epoch: nil, sequence: 0)

    enum CodingKeys: String, CodingKey {
        case epoch = "e", sequence = "s"
    }
}

/// What a lane sent, kept before it is sent (TC#57/#60). Every record gets the next number of this
/// run; a reader that lost the connection, or found a gap, asks from its cursor and gets what followed,
/// instead of waiting for iCloud. Only memory: the lane takes nothing older than its `freshness`, and
/// iCloud keeps everything for longer.
struct CompanionLaneJournal {
    struct Entry {
        let sequence: UInt64
        let packet: CompanionLanePacket
        /// The record's own time, which the reader's freshness check reads.
        let sealedAt: Date
    }

    static let maximumEntries = 512
    /// A whole answer must fit what the relay buffers for one phone (2 MB of text) with room to spare:
    /// sealed bytes grow by a third in the frame and again by the escaping of the outer message. What
    /// is older than that comes from iCloud.
    static let maximumBytes = 1024 * 1024

    let epoch: String
    private(set) var entries: [Entry] = []
    /// The number the next record gets; numbers start at 1, so 0 means "nothing yet".
    private(set) var next: UInt64 = 1
    private var bytes = 0

    init(epoch: String = UUID().uuidString) {
        self.epoch = epoch
    }

    /// Numbers the packets in order and keeps them; the oldest go past the count or the size.
    mutating func keep(_ packets: [CompanionLanePacket]) -> [Entry] {
        let kept = packets.map { packet in
            defer { next += 1 }
            return Entry(sequence: next, packet: packet, sealedAt: Self.sealedAt(packet))
        }
        entries += kept
        bytes += kept.reduce(0) { $0 + $1.packet.sealed.count }
        while entries.count > Self.maximumEntries || bytes > Self.maximumBytes, let first = entries.first {
            bytes -= first.packet.sealed.count
            entries.removeFirst()
        }
        return kept
    }

    /// The record time a packet carries; one that does not read counts as long past.
    static func sealedAt(_ packet: CompanionLanePacket) -> Date {
        UInt64(packet.time).map { Date(timeIntervalSince1970: Double(bitPattern: $0)) } ?? .distantPast
    }

    /// A removed record's kept versions go: an answer must not bring back what the sender deleted.
    mutating func drop(_ names: Set<String>, inZone zone: String) {
        var dropped = 0
        entries.removeAll { entry in
            guard entry.packet.zone == zone, names.contains(entry.packet.name) else { return false }
            dropped += entry.packet.sealed.count
            return true
        }
        bytes -= dropped
    }

    /// What follows a reader's cursor and is still fresh, only the newest version of each record. A
    /// cursor of another run gets everything fresh: the reader cannot know what this run sent.
    func after(_ cursor: CompanionLaneCursor, sealedSince oldest: Date) -> [Entry] {
        let from = cursor.epoch == epoch ? cursor.sequence : 0
        let fresh = entries.filter { $0.sequence > from && $0.sealedAt >= oldest }
        let newest = fresh.reduce(into: [String: UInt64]()) { $0["\($1.packet.zone)/\($1.packet.name)"] = $1.sequence }
        return fresh.filter { newest["\($0.packet.zone)/\($0.packet.name)"] == $0.sequence }
    }
}

/// The reader's side: a cursor per sender's run, so two senders at once do not move each other's, and
/// when it last asked to catch up.
struct CompanionLaneReader {
    static let askInterval: TimeInterval = 2
    private static let maximumRuns = 8

    /// The last number held per run, and when the run was last heard (a count), to let the oldest go.
    private var runs: [String: (sequence: UInt64, heard: Int)] = [:]
    private var heard = 0
    /// The run heard from last; a new connection asks from its cursor.
    private(set) var latest: String?
    private var asked: (cursor: CompanionLaneCursor, at: Date)?

    func cursor(for epoch: String?) -> CompanionLaneCursor {
        guard let epoch else { return .none }
        return CompanionLaneCursor(epoch: epoch, sequence: runs[epoch]?.sequence ?? 0)
    }

    /// Notes a numbered frame. Returns the cursor to ask from when something is missing; the same
    /// cursor at most once every `askInterval`, so a lost answer is asked again by a later frame, not in
    /// a loop. An answer to this very cursor moves it to its end even over a gap: what is not in the
    /// sender's journal any more only iCloud has. So does an answer to another run's cursor, which
    /// carries everything fresh.
    mutating func note(
        epoch: String, first: UInt64, last end: UInt64, answering asked: CompanionLaneCursor?, now: Date,
    ) -> CompanionLaneCursor? {
        let mine = cursor(for: epoch)
        let known = runs[epoch] != nil
        let contiguous = known ? first <= mine.sequence + 1 : first == 1
        let answersMe = asked == mine || (asked != nil && asked?.epoch != epoch)
        guard contiguous || answersMe else { return ask(from: mine, now: now) }
        // Every start of a phone is a new run: the one heard from longest ago goes.
        if !known, runs.count >= Self.maximumRuns, let gone = runs.min(by: { $0.value.heard < $1.value.heard })?.key {
            runs[gone] = nil
        }
        heard += 1
        runs[epoch] = (max(mine.sequence, end), heard)
        latest = epoch
        return nil
    }

    /// Asks from the cursor of the run heard last, as on every new connection.
    mutating func ask(now: Date, force: Bool = false) -> CompanionLaneCursor? {
        ask(from: cursor(for: latest), now: now, force: force)
    }

    private mutating func ask(
        from cursor: CompanionLaneCursor, now: Date, force: Bool = false,
    ) -> CompanionLaneCursor? {
        if !force, let asked, asked.cursor == cursor, now.timeIntervalSince(asked.at) < Self.askInterval {
            return nil
        }
        asked = (cursor, now)
        return cursor
    }
}
