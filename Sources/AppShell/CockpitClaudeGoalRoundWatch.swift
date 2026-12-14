import ClaudeCLIAdapter
import Foundation

/// When `pauseLoopingClaudeGoals` reads a tile's transcript (TC#52). The full sweep reads every running tile
/// once a minute. Claude's goal check can start a round every 3–5 s, so a minute let 7–9 rounds pass, and
/// twice Claude's own cap of 9 ended the loop first (journey on build 2040). Between sweeps a tile is read
/// again only after its transcript grew by a goal-check round: a probe reads only the bytes appended since
/// the last pass and looks for the round's "Stop hook feedback" record. A working tile costs a file stat
/// per pass; the 400 KB read follows only for a new round.
struct CockpitClaudeGoalRoundWatch {
    static let sweepInterval: TimeInterval = 60
    static let marker = Data("Stop hook feedback".utf8)
    /// At most this much of the appended bytes is probed; a round's record opens its turn.
    static let probeBytes: UInt64 = 400_000

    struct Probe: Equatable, Sendable {
        let size: UInt64
        let newRound: Bool
    }

    private(set) var lastSweep = Date.distantPast
    /// Each transcript's size at its last probe, by conversation: a new thread starts without one.
    private(set) var sizes: [UUID: UInt64] = [:]

    /// Starts a pass; true for the minute's full sweep. The sizes stay: a tile the sweep skips (a dialog, a
    /// busy typing slot) keeps its offset, so a round written meanwhile still counts at the next pass.
    mutating func startPass(now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(lastSweep) >= Self.sweepInterval else { return false }
        lastSweep = now
        return true
    }

    mutating func note(_ probe: Probe?, for id: UUID) {
        sizes[id] = probe?.size
    }

    /// Whether this pass reads the tile's transcript: on the sweep, else after a new goal-check round.
    static func reads(_ probe: Probe?, sweep: Bool) -> Bool {
        sweep || probe?.newRound == true
    }

    /// The transcript's size and whether the bytes after `offset` hold a new goal-check round. A transcript
    /// seen for the first time, or rewritten shorter (compaction, restart), starts over from its size.
    static func probe(_ url: URL, after offset: UInt64?) -> Probe? {
        guard let size = ClaudeFileStamp.of(url)?.size else { return nil }
        guard let offset, size > offset, let file = try? FileHandle(forReadingFrom: url) else {
            return .init(size: size, newRound: false)
        }
        defer { try? file.close() }
        // A record cut at the last probe's end is read whole.
        let overlap = min(offset, UInt64(marker.count))
        let count = min(size - offset + overlap, probeBytes)
        guard (try? file.seek(toOffset: offset - overlap)) != nil,
              let appended = try? file.read(upToCount: Int(count))
        else { return .init(size: size, newRound: false) }
        return .init(size: size, newRound: appended.range(of: marker) != nil)
    }
}

extension CockpitRootView {
    /// The tile's transcript when this pass reads it (`CockpitClaudeGoalRoundWatch`), else nil.
    func goalLoopTranscript(_ session: WorkspaceSession, conversation: UUID, sweep: Bool) async -> ClaudeTranscript? {
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let offset = CockpitClaudeGoalLoops.watch.sizes[conversation]
        typealias Read = (probe: CockpitClaudeGoalRoundWatch.Probe?, transcript: ClaudeTranscript?)
        let read = await Task.detached(priority: .utility, operation: { () -> Read in
            let url = ClaudeTranscriptStore.transcriptURL(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            )
            let probe = CockpitClaudeGoalRoundWatch.probe(url, after: offset)
            guard CockpitClaudeGoalRoundWatch.reads(probe, sweep: sweep) else { return (probe, nil) }
            return (probe, ClaudeTranscript.readCheckingCockpitTools(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                tailBytes: 400_000,
            ))
        }).value
        CockpitClaudeGoalLoops.watch.note(read.probe, for: conversation)
        return read.transcript
    }
}
