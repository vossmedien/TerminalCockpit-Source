import CompanionAPI
import Foundation
import OSLog

@MainActor
extension CompanionBridge {
    func publish(
        _ snapshot: CompanionMacSnapshot,
        level: CompanionAccessLevel,
        now: Date,
    ) async throws -> Bool {
        let hold = pacing.hold(now: now)
        if hold == .all, let failure = lastPublishFailure {
            throw failure
        }
        let heartbeatDue = now.timeIntervalSince(lastHeartbeat) >= CompanionHeartbeat.interval || level != lastLevel
        let generation = connectionGeneration, waking = wakingQuestions
        // Encoding runs off the main actor: with ~40 changed sessions it took a quarter of the main
        // thread (sample of build 1615) and delayed every loop slot. `isSyncing` keeps one encoder.
        let publication = try await Self.envelopes(
            snapshot, level: level, now: now, heartbeatDue: heartbeatDue, dashboardURL: dashboardURL,
            cache: sessionPayloadCache,
        )
        guard generation == connectionGeneration else { return false }
        sessionPayloadCache = publication.cache
        let (changed, woken, deferrable) = claimDueChanges(publication, waking: waking, hold: hold, now: now)
        defer { releaseUploads(changed) }
        var current = Set(publication.items.map(\.recordName))
        if publication.omittedOrchestrator {
            // The optional status record did not encode. Its prior accepted version is still the
            // phone's last known state and must not be treated as an orphan.
            current.insert("\(CompanionItemKind.orchestrator.rawValue).orchestrator")
        }
        let removed = hold == .none ? vanished(from: current) : []
        var failure = await noting(now: now) { try await self.removeVanished(removed) }
        guard generation == connectionGeneration else { return false }
        if failure.map(Self.isBusy) != true {
            let refused = await saveMirror(
                changed, woken: woken, deferrable: deferrable, publication: publication, level: level, now: now,
            )
            failure = refused ?? failure
        }
        guard generation == connectionGeneration else { return false }
        if hold == .none, failure.map(Self.isBusy) != true {
            let refused = await noting(now: now) {
                try await self.removeOrphanedRecords(current: current, now: now)
            }
            failure = failure ?? refused
        }
        logSync(questions: snapshot.questions.count, changed: changed.count, vanished: removed.count)
        await persistMirrorLedger(now: now, generation: generation)
        if let failure {
            throw failure
        }
        return publication.omittedOrchestrator
    }

    private func saveMirror(
        _ changed: [CompanionEnvelope], woken: Set<String>, deferrable: Set<String>, publication: Publication,
        level: CompanionAccessLevel, now: Date,
    ) async -> Error? {
        do {
            try await saveUploads(
                changed, woken: woken, materials: publication.materials, now: now, deferrable: deferrable,
            ) { batch in
                if batch.contains(where: { $0.kind == .heartbeat }) {
                    self.lastHeartbeat = now
                    self.lastLevel = level
                }
            }
            return nil
        } catch { return error }
    }

    /// A refused removal counts like a refused save; without the pause it came back every tick.
    private func noting(now: Date, _ removal: () async throws -> Void) async -> Error? {
        do {
            try await removal()
            return nil
        } catch {
            noteRefusal(error, now: now)
            return error
        }
    }

    /// Removals go first and never wait for the saves: on 25.10.2026 a session batch failed every
    /// tick for six hours, the throw skipped every removal, and the iPhone kept showing questions
    /// the Mac had closed long ago; 25 answers to them were refused as "nicht mehr offen".
    /// Not while CloudKit is refusing: they stay known and go with the next full pass.
    private func removeVanished(_ removed: [String]) async throws {
        // Sessions last: up to 200 of the last run's may leave in one pass, and must not hold the rest.
        for kind in [CompanionItemKind.question, .chat, .orchestrator, .inbox, .session] {
            let names = removed.filter { $0.hasPrefix("\(kind.rawValue).") }
            try await transport.delete(recordNames: names, in: kind.zone)
            logRemoval(names, kind: kind)
        }
        noteUploads(saved: [], removed: removed, woken: [])
    }

    /// One request a pass: sessions leaving the mirror together must not hold it either. A session the
    /// last run saved and this one no longer mirrors (the selection, 10.11.2026) leaves the same way,
    /// before the orphan sweep would remove some 1,450 of them in one go.
    private func vanished(from current: Set<String>) -> [String] {
        let earlier = mirrorLedger.material.keys.filter { $0.hasPrefix("\(CompanionItemKind.session.rawValue).") }
        let names = Set(uploaded.keys.filter(Self.mirrorsCurrentState)).union(earlier).subtracting(current)
        return Array(names.sorted().prefix(CompanionMirrorPacing.removalsPerPass))
    }

    private static func mirrorsCurrentState(_ recordName: String) -> Bool {
        [CompanionItemKind.session, .question, .chat, .orchestrator, .inbox]
            .contains { recordName.hasPrefix("\($0.rawValue).") }
    }
}

@MainActor
public extension CompanionBridge {
    func flushMirrorLedger() {
        mirrorLedger.flush(to: defaults)
    }

    /// Fast path for questions: uploads new or changed questions at once, so the push leaves when
    /// the Mac sees the question instead of on the next full tick. Removals stay with `sync`; during
    /// a hold the next pass carries them.
    func publishQuestions(
        _ questions: [CompanionQuestion], level: CompanionAccessLevel, now: Date = Date(),
    ) async {
        guard level != .off, isPrepared, !isDisconnecting, pacing.hold(now: now) != .all else { return }
        let items = questions.compactMap { try? CompanionEnvelope.encode($0, updatedAt: now) }
        let changed = claimUploads(items.filter { uploaded[$0.recordName] != $0.payload })
        guard !changed.isEmpty else { return }
        defer { releaseUploads(changed) }
        let generation = connectionGeneration
        fastPublishCount += 1
        defer {
            fastPublishCount -= 1
            if fastPublishCount == 0 {
                fastPublishWaiters.forEach { $0.resume() }
                fastPublishWaiters.removeAll()
            }
        }
        do {
            try await saveUploads(changed, now: now)
        } catch {
            if generation == connectionGeneration {
                lastError = error.localizedDescription
            }
        }
    }
}

extension CompanionBridge {
    /// A failure no record causes (network, timeout, account, quota, cancel, CloudKit's rate limit):
    /// splitting would only send more and hold the pass for N timeouts. The pass ends.
    nonisolated static func isTransportFailure(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == "CKErrorDomain" else { return error.domain == NSURLErrorDomain }
        return [3, 4, 7, 9, 20, 25, 36].contains(error.code)
    }

    /// CloudKit's "later" (`CKErrorRetryAfterKey`): the transport refuses every write until then.
    nonisolated static func retryAfter(of error: Error) -> TimeInterval? {
        ((error as NSError).userInfo["CKRetryAfter"] as? NSNumber)?.doubleValue
    }

    /// CloudKit is refusing load, not this record: service unavailable (6, underlying 2009), rate
    /// limited (7), zone busy (23), or any refusal that names a time.
    nonisolated static func isBusy(_ error: Error) -> Bool {
        let error = error as NSError
        return retryAfter(of: error) != nil || (error.domain == "CKErrorDomain" && [6, 7, 23].contains(error.code))
    }

    private static let fieldLog = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "companion-publish")
    /// A status backlog this large is one change common to many records, not ordinary work.
    static let massChange = 20

    /// Which top-level fields moved in a large status backlog, by name and count, never content
    /// (`unknown`: new, or saved before this run).
    func logChangedFields(_ status: [CompanionEnvelope], materials: [String: CompanionMirrorMaterial]) {
        guard status.count >= Self.massChange else { return }
        var counts: [String: Int] = [:], unknown = 0
        for item in status {
            guard let material = materials[item.recordName], let earlier = mirrorLedger.fields[item.recordName]
            else {
                unknown += 1
                continue
            }
            for field in material.changedFields(since: earlier) where Self.isFieldName(field) {
                counts[field, default: 0] += 1
            }
        }
        let fields = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(12).map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let line = "mirror status fields: \(status.count) records; \(fields.isEmpty ? "-" : fields); unknown \(unknown)"
        Self.fieldLog.notice("\(line, privacy: .public)")
    }

    private static func isFieldName(_ name: String) -> Bool {
        name.count <= 40 && name.first?.isLetter == true && name
            .allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}
