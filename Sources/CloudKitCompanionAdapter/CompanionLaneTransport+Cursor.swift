import CloudKit
import Foundation

/// The numbered half of the lane (TC#57/#60): the journal kept before sending, the questions a device
/// asks from its cursor and the answers to them.
extension CompanionLaneTransport {
    /// The lane is open and the other device listens (`sink`), or it is gone (`nil`). A new sink asks
    /// the other device for what followed this device's cursor, and answers a question that waited.
    public func attach(_ sink: Sink?) {
        let now = clock()
        let (asking, answer) = state.withLock { state -> (CompanionLaneCursor?, Outgoing?) in
            state.sink = sink
            guard sink != nil else { return (nil, nil) }
            let answer = state.unanswered.map { Self.answer($0, in: &state, oldest: oldest(now)) }
            state.unanswered = nil
            return (state.reader.ask(now: now, force: true), answer)
        }
        guard let sink else { return }
        if let question = asking.flatMap(CompanionLaneFrame.asking) {
            sink(question)
        }
        answer?.frames.forEach(sink)
    }

    /// Keeps the records under their numbers and sends them while a lane is attached; returns whether
    /// it was. Kept first: a frame lost on the way is in the journal when the other device asks.
    @discardableResult
    func sendAhead(_ records: [CKRecord]) -> Bool {
        let packets = records.compactMap(CompanionLaneFrame.packet)
        let sending = state.withLock { state -> (Sink, Outgoing)? in
            guard let sink = state.sink else { return nil }
            let names = packets.map(\.name)
            state.ahead.removeAll(where: names.contains)
            state.ahead.append(contentsOf: names)
            // The oldest go: a save that old has long been answered by iCloud.
            state.ahead.removeFirst(max(0, state.ahead.count - Self.maximumWaiting))
            let kept = state.journal.keep(packets)
            return (sink, Outgoing(entries: kept, epoch: state.journal.epoch, next: state.journal.next))
        }
        guard let sending else { return false }
        // Framing runs outside the lock: the main actor asks `hasWaiting`.
        sending.1.frames.forEach(sending.0)
        return true
    }

    /// Records iCloud holds, for the next device that asks; nothing is sent now.
    func keep(_ records: [CKRecord]) {
        let packets = records.compactMap(CompanionLaneFrame.packet)
        guard !packets.isEmpty else { return }
        state.withLock { state in
            // Removed while the save waited for iCloud: that version must not come back with an answer.
            let current = packets.filter { packet in
                state.removed["\(packet.zone)/\(packet.name)"]
                    .map { CompanionLaneJournal.sealedAt(packet) > $0 } ?? true
            }
            _ = state.journal.keep(current)
        }
    }

    /// Numbered records on their way out; framed outside the lock.
    struct Outgoing {
        var entries: [CompanionLaneJournal.Entry]
        var epoch: String
        var next: UInt64
        var answering: CompanionLaneCursor?

        var frames: [String] {
            CompanionLaneFrame.frames(entries, epoch: epoch, next: next, answering: answering)
        }
    }

    /// The answer to a reader's cursor: what followed it and is still fresh, or an empty answer naming
    /// the next number.
    static func answer(_ cursor: CompanionLaneCursor, in state: inout State, oldest: Date) -> Outgoing {
        let journal = state.journal, entries = journal.after(cursor, sealedSince: oldest)
        let names = entries.map(\.packet.name)
        state.ahead.removeAll(where: names.contains)
        state.ahead.append(contentsOf: names)
        state.ahead.removeFirst(max(0, state.ahead.count - Self.maximumWaiting))
        return Outgoing(entries: entries, epoch: journal.epoch, next: journal.next, answering: cursor)
    }

    func oldest(_ now: Date) -> Date {
        max(now.addingTimeInterval(-freshness), since)
    }

    /// The numbers and questions a frame carries: answers a question, moves the cursor, asks when
    /// something is missing. Packets are read either way; a replayed one is dropped as already seen.
    func respond(to contents: CompanionLaneContents, now: Date) {
        let (sink, answer, missing) = state.withLock { state -> (Sink?, Outgoing?, CompanionLaneCursor?) in
            var answer: Outgoing?
            if let asked = contents.asking {
                if state.sink == nil {
                    state.unanswered = asked
                } else if let last = state.answered, last.cursor == asked,
                          now.timeIntervalSince(last.at) < CompanionLaneReader.askInterval {
                    // The same question again so soon: the answer is still on its way.
                } else {
                    state.answered = (asked, now)
                    answer = Self.answer(asked, in: &state, oldest: oldest(now))
                }
            }
            var missing: CompanionLaneCursor?
            if let epoch = contents.epoch, let first = contents.first, let last = contents.last {
                missing = state.reader.note(
                    epoch: epoch, first: first, last: last, answering: contents.answering, now: now,
                )
            }
            return (state.sink, answer, missing)
        }
        guard let sink else { return }
        answer?.frames.forEach(sink)
        if let question = missing.flatMap(CompanionLaneFrame.asking) {
            sink(question)
        }
    }
}
