import CoreDomain
import Foundation
import SessionFeature

/// Signal before screen (TC#80, ADR 0060). The periodic pass reads a tile's screen only where no live
/// agent signal speaks, or where a live signal says blocked and the dialog itself is only on screen;
/// and then only after new output (`outputSequence`). The text is taken on the main actor, because
/// the terminal lives there; classifying it runs off the main thread.
extension CodexScreenActivity {
    /// One running tile as the periodic pass sees it.
    struct PassTile {
        let id: SessionID
        let lifecycle: TerminalLifecycleController
        let isClaude: Bool
        let isOpenCode: Bool
        /// Antigravity's footer is its only work signal (`antigravityWorks`).
        var isAntigravity = false
    }

    /// The screens this pass may use. A tile whose live signal speaks gets none and is not read;
    /// a tile with new output since its last read is read now and classified off the main thread,
    /// meanwhile its previous screen of the same binding stands in. `classified` runs on the main
    /// actor once the new screens are in place, to publish them at once instead of a pass later.
    /// `readsNewOutput: false` only publishes (the call after a classification).
    func periodicScreens(
        _ tiles: [PassTile], signals: any AgentSignalPort, now: Date = Date(), readsNewOutput: Bool = true,
        classified: @escaping @MainActor () -> Void = {},
    ) -> [SessionID: Screen] {
        var result: [SessionID: Screen] = [:]
        var reads: [(read: Screen.Read, tile: PassTile)] = []
        for tile in tiles {
            let decision = AgentScreenReadPolicy.decide(
                signal: signals.signal(for: tile.id), outputChangedAt: noteOutput(of: tile, now: now), now: now,
                trustedSince: signalsTrustedSince,
            )
            guard decision != .signal else { continue }
            let previous = screens[tile.id].flatMap {
                $0.lifecycle === tile.lifecycle && $0.isClaude == tile.isClaude
                    && $0.isOpenCode == tile.isOpenCode && $0.isAntigravity == tile.isAntigravity
                    ? $0 : nil
            }
            result[tile.id] = previous
            guard readsNewOutput, previous?.matches(
                tile.lifecycle,
                isClaude: tile.isClaude,
                isOpenCode: tile.isOpenCode,
                isAntigravity: tile.isAntigravity,
            )
                != true, !isClassifying(tile) else { continue }
            reads.append((Screen.Read(lifecycle: tile.lifecycle, at: now), tile))
            self.reads.record(decision == .detail ? .detail : .periodic, now: now)
        }
        classify(reads, classified: classified)
        return result
    }

    /// When the pass last saw a tile's output change; nil before a change was seen (a first sight is
    /// no proof of output after the last report).
    private func noteOutput(of tile: PassTile, now: Date) -> Date? {
        let lifecycle = ObjectIdentifier(tile.lifecycle), sequence = tile.lifecycle.outputSequence
        guard let mark = outputMarks[tile.id], mark.lifecycle == lifecycle else {
            outputMarks[tile.id] = .init(lifecycle: lifecycle, sequence: sequence, changedAt: nil)
            return nil
        }
        guard mark.sequence != sequence else { return mark.changedAt }
        outputMarks[tile.id] = .init(lifecycle: lifecycle, sequence: sequence, changedAt: now)
        return now
    }

    /// This output is already being classified; newer output is read again (an older result that
    /// lands later yields to it, see `classify`).
    private func isClassifying(_ tile: PassTile) -> Bool {
        classifying[tile.id].map {
            $0.lifecycle === tile.lifecycle && $0.sequence == tile.lifecycle.outputSequence
        } ?? false
    }

    func retainOutputMarks(for running: Set<SessionID>) {
        outputMarks = outputMarks.filter { running.contains($0.key) }
    }

    private func classify(_ reads: [(read: Screen.Read, tile: PassTile)], classified: @escaping @MainActor () -> Void) {
        guard !reads.isEmpty else { return }
        let rules = ScreenStateRuleStore.shared.rules
        let jobs = reads.map {
            (
                text: $0.read.text, isClaude: $0.tile.isClaude, isOpenCode: $0.tile.isOpenCode,
                isAntigravity: $0.tile.isAntigravity,
            )
        }
        for (read, tile) in reads {
            classifying[tile.id] = read
        }
        classification = Task { [weak self] in
            let results = await Task.detached(priority: .userInitiated) {
                jobs
                    .map {
                        Classification(
                            text: $0.text, isClaude: $0.isClaude, isOpenCode: $0.isOpenCode,
                            isAntigravity: $0.isAntigravity, rules: rules,
                        )
                    }
            }.value
            guard let self else { return }
            for (job, result) in zip(reads, results) {
                if let pending = classifying[job.tile.id], pending.lifecycle === job.read.lifecycle,
                   pending.sequence == job.read.sequence {
                    classifying[job.tile.id] = nil
                }
                // An on-demand read of the same or newer output, taken meanwhile, stays.
                if let current = screens[job.tile.id], current.lifecycle === job.read.lifecycle,
                   current.sequence >= job.read.sequence, current.isClaude == job.tile.isClaude,
                   current.isOpenCode == job.tile.isOpenCode, current.isAntigravity == job.tile.isAntigravity {
                    continue
                }
                screens[job.tile.id] = Screen(
                    read: job.read, isClaude: job.tile.isClaude, isOpenCode: job.tile.isOpenCode,
                    isAntigravity: job.tile.isAntigravity, classification: result,
                )
            }
            classified()
        }
    }
}

extension CodexScreenActivity {
    struct OutputMark {
        let lifecycle: ObjectIdentifier
        let sequence: Int
        let changedAt: Date?
    }
}
