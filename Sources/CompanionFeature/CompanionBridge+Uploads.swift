import CompanionAPI
import Foundation

extension CompanionBridge {
    /// Keep record kinds in separate CloudKit writes. Custom zones can reject an entire write
    /// when one record fails; a bad inbox event must not take down the heartbeat or sessions.
    /// A later failed batch must not resend earlier saved content or ring its questions again.
    /// A refused write is not retried whole: on 26.10.2026 the same 100 session records failed every
    /// tick (CKError 6, underlying 2009), the throw left 320 changed records unsaved and retried them
    /// all every few seconds; the iPhone's history stalled. The kind's batch size shrinks; a record
    /// refused alone goes last from then on and holds nothing else. CloudKit saying it is busy
    /// (`isBusy`) ends the pass after that: halves tried at once sent more than before, ever smaller
    /// writes every few seconds (31.10.2026, 500 writes in ten minutes), and every refusal met the next.
    func saveUploads(
        _ items: [CompanionEnvelope], woken: Set<String> = [],
        materials: [String: CompanionMirrorMaterial] = [:], now: Date = Date(), deferrable: Set<String> = [],
        didSave: ([CompanionEnvelope]) -> Void = { _ in },
    ) async throws {
        let generation = connectionGeneration
        let items = items.filter { !refusedUploads.contains($0.recordName) }
            + items.filter { refusedUploads.contains($0.recordName) }
        var start = 0, firstFailure: Error?, budget = CompanionMirrorPassBudget(clock: pacing.clock)
        defer {
            if budget.deferred > 0 {
                logUploadBatch(budget.deferred, event: "deferred to the next pass")
            }
        }
        while start < items.count {
            guard generation == connectionGeneration, !isDisconnecting else { return }
            // What the user waits for is never deferred; the backlog keeps to the pass's time.
            guard !deferrable.contains(items[start].recordName) || budget.fitsAnother() else {
                budget.deferred += 1
                start += 1
                continue
            }
            let batch = nextBatch(items, from: start, deferrable: deferrable), began = budget.now()
            logUploadBatch(batch.count, event: "attempt")
            logAlertPublish(batch, event: "attempt")
            do {
                try await transport.save(batch)
            } catch {
                budget.note(began)
                start += try noteFailedBatch(error, batch: batch, now: now)
                firstFailure = firstFailure ?? error
                continue
            }
            budget.note(began)
            logUploadBatch(batch.count, event: "saved")
            logAlertPublish(batch, event: "saved")
            guard generation == connectionGeneration else { return }
            noteUploads(saved: batch, removed: [], woken: woken.intersection(batch.map(\.recordName)))
            noteMaterial(batch, materials: materials, now: now)
            noteSavedBatch(batch, now: now)
            didSave(batch)
            start += batch.count
        }
        if let firstFailure {
            throw firstFailure
        }
    }

    /// A transport failure or CloudKit being busy ends the pass; a record's refusal moves past it.
    private func noteFailedBatch(_ error: Error, batch: [CompanionEnvelope], now: Date) throws -> Int {
        logFailure(error, phase: "save \(batch[0].kind.rawValue)")
        guard !Self.isTransportFailure(error) else {
            if Self.isBusy(error) {
                noteBusy(error, now: now)
            }
            throw error
        }
        let passed = noteRefusedBatch(batch)
        if Self.isBusy(error) {
            noteBusy(error, now: now)
            throw error
        }
        return passed
    }

    /// The next write: records of one kind, up to the kind's batch size and the request size. A record
    /// refused alone goes alone again: in a write with others it would halve their writes once more.
    /// One kind a write; a lease or reply never carries backlog that the pass's time would have deferred.
    private func nextBatch(
        _ items: [CompanionEnvelope], from start: Int, deferrable: Set<String> = [],
    ) -> [CompanionEnvelope] {
        guard !refusedUploads.contains(items[start].recordName) else { return [items[start]] }
        let kind = items[start].kind, limit = uploadBatching[kind]?.limit ?? Self.batchCount
        let waits = deferrable.contains(items[start].recordName)
        var end = start + 1, bytes = items[start].payload.count
        while end < items.count, end - start < limit, items[end].kind == kind,
              deferrable.contains(items[end].recordName) == waits, !refusedUploads.contains(items[end].recordName),
              bytes + items[end].payload.count <= Self.batchBytes {
            bytes += items[end].payload.count
            end += 1
        }
        return Array(items[start ..< end])
    }

    /// A refused write of several records halves the kind's writes; a record refused alone is passed
    /// over. One the halving singled out goes last from now on; a lone chat reply or the orchestrator
    /// status that met a server backoff keeps its place before the session backlog. Returns how many
    /// records the pass moves past.
    private func noteRefusedBatch(_ batch: [CompanionEnvelope]) -> Int {
        let kind = batch[0].kind
        guard batch.count == 1 else {
            uploadBatching[kind] = (max(1, batch.count / 2), 0)
            return 0
        }
        logUploadBatch(1, event: "refused alone \(batch[0].recordName)")
        // Refused twice: it is the record, not the moment. It must not hold every pass at its place.
        let refusals = refusedAlone[batch[0].recordName, default: 0] + 1
        refusedAlone[batch[0].recordName] = refusals
        if uploadBatching[kind] != nil || refusals >= 2 {
            refusedUploads.insert(batch[0].recordName)
        }
        return 1
    }

    /// A kind's smaller batch grows back after ten clean writes; a saved record is no longer refused.
    private func noteSavedBatch(_ batch: [CompanionEnvelope], now: Date) {
        refusedUploads.subtract(batch.map(\.recordName))
        batch.forEach { refusedAlone[$0.recordName] = nil }
        pacing.noteAccepted(now: now)
        guard let kind = batch.first?.kind, let batching = uploadBatching[kind] else { return }
        guard batching.successes + 1 >= 10 else {
            uploadBatching[kind] = (batching.limit, batching.successes + 1)
            return
        }
        uploadBatching[kind] = batching.limit * 2 >= Self.batchCount ? nil : (batching.limit * 2, 0)
    }

    /// Whatever write CloudKit refused for load: the same pause.
    func noteRefusal(_ error: Error, now: Date) {
        if Self.isBusy(error) {
            noteBusy(error, now: now)
        }
    }

    private func noteBusy(_ error: Error, now: Date) {
        lastPublishFailure = error
        pacing.noteBusy(retryAfter: Self.retryAfter(of: error), now: now)
    }

    /// One CloudKit write stays well below its request size: 100 session records with their messages
    /// failed as one write on every tick (25.10.2026, CKError 6). A single larger record goes alone.
    static let batchBytes = 1_000_000
    static let batchCount = 100

    /// Takes the items no other upload is already saving with the same payload and marks them; every
    /// save in the alert zone sends a push, so a question saved twice rang twice on the iPhone.
    func claimUploads(_ items: [CompanionEnvelope]) -> [CompanionEnvelope] {
        let claimed = items.filter { $0.kind == .heartbeat || uploading[$0.recordName] != $0.payload }
        for item in claimed {
            uploading[item.recordName] = item.payload
        }
        return claimed
    }

    func releaseUploads(_ items: [CompanionEnvelope]) {
        for item in items where uploading[item.recordName] == item.payload {
            uploading[item.recordName] = nil
        }
    }

    /// The items a full sync saves: changed since their last upload, the heartbeat, or a question the
    /// iPhone is to be woken for (`woken`, taken before the save).
    /// `waking` is the set as the snapshot was taken: a refusal that arrives while the snapshot is
    /// encoded wakes the phone on the next tick, against a snapshot read after it.
    func claimChanges(
        _ items: [CompanionEnvelope], waking: Set<String>? = nil,
    ) -> (items: [CompanionEnvelope], woken: Set<String>) {
        let waking = waking ?? wakingQuestions
        let changed = claimUploads(items.filter {
            uploaded[$0.recordName] != $0.payload || $0.kind == .heartbeat || waking.contains($0.recordName)
        })
        return (changed, waking.intersection(changed.map(\.recordName)))
    }

    /// Claims what this pass may write, what the user waits for first. A status change waits for the
    /// next status pass, a record that only aged for the next aged pass. A lease the iPhone needs
    /// renewed (it drops one after `CompanionNativeWorkSnapshot.currentFor`) goes before the backlog and
    /// is never deferred. All share `recordsPerPass`, oldest first; the rest stays due. An unchanged
    /// record of the last run counts as uploaded. `deferrable` may wait when the pass's time runs short.
    func claimDueChanges(
        _ publication: Publication, waking: Set<String>, hold: CompanionMirrorPacing.Hold, now: Date,
    ) -> (items: [CompanionEnvelope], woken: Set<String>, deferrable: Set<String>) {
        var due: [CompanionMirrorPacing.Track: [CompanionEnvelope]] = [:]
        let isLeased = { (item: CompanionEnvelope) in publication.materials[item.recordName]?.isLeased == true }
        // Every record that may age counts, whether it moved this tick or not: a count that changes from
        // tick to tick moves every record's refresh with it and brings bursts (TC#33).
        let displays = publication.items.count { [.session, .orchestrator].contains($0.kind) && !isLeased($0) }
        for item in publication.items {
            let material = publication.materials[item.recordName]
            if let track = track(of: item, material: material, displays: displays, waking: waking, now: now) {
                due[track, default: []].append(item)
            }
        }
        let prompt = due[.prompt] ?? [], limit = CompanionMirrorPacing.recordsPerPass
        let agedDue = hold == .none && pacing.agedIsDue(now: now) && due[.aged]?.isEmpty == false
        let aged = agedDue ? oldestFirst(due[.aged] ?? []) : []
        let dueLeases = aged.filter(isLeased)
        let leases = Array(dueLeases.prefix(CompanionMirrorPacing.agedRecordsPerPass))
        var backlog: [CompanionEnvelope] = []
        if hold == .none, pacing.statusIsDue(now: now), let status = due[.status] {
            logChangedFields(status, materials: publication.materials)
            backlog += oldestFirst(status).prefix(limit - leases.count)
            pacing.noteStatusPass(now: now)
        }
        if agedDue {
            let room = min(CompanionMirrorPacing.agedRecordsPerPass, limit - backlog.count) - leases.count
            let display = aged.filter { !isLeased($0) }
            backlog += display.prefix(max(0, room))
            // No room left, or more leases due than one pass takes: the rest goes with the next tick (TC#33).
            if leases.count == dueLeases.count, room > 0 || display.isEmpty {
                pacing.noteAgedPass(now: now)
            }
        }
        let dueLeaseCount = due[.aged, default: []].count(where: isLeased)
        noteTracks(due, leases: dueLeaseCount, selected: prompt.count + leases.count + backlog.count, now: now)
        let changed = claimUploads(prompt + leases + backlog)
        let deferrable = Set(backlog.map(\.recordName)).intersection(changed.map(\.recordName))
        return (changed, waking.intersection(changed.map(\.recordName)), deferrable)
    }

    /// Records apart from sessions first (coordinator, inbox), then the longest unsaved.
    private func oldestFirst(_ items: [CompanionEnvelope]) -> [CompanionEnvelope] {
        items.enumerated().sorted { first, second in
            let (one, two) = (first.element, second.element)
            guard (one.kind == .session) == (two.kind == .session) else { return two.kind == .session }
            let savedOne = mirrorLedger.savedAt[one.recordName] ?? .distantPast
            let savedTwo = mirrorLedger.savedAt[two.recordName] ?? .distantPast
            return savedOne == savedTwo ? first.offset < second.offset : savedOne < savedTwo
        }.map(\.element)
    }

    private func track(
        of item: CompanionEnvelope, material: CompanionMirrorMaterial?, displays: Int, waking: Set<String>, now: Date,
    ) -> CompanionMirrorPacing.Track? {
        let name = item.recordName
        if item.kind == .heartbeat || waking.contains(name) {
            return .prompt
        }
        if uploaded[name] == item.payload {
            return nil
        }
        guard let material, mirrorLedger.material[name] == material.digest else {
            return item.kind == .chat || item.kind == .question ? .prompt : .status
        }
        guard let saved = mirrorLedger.savedAt[name] else {
            mirrorLedger.noteAdopted(name, now: now)
            uploaded[name] = item.payload
            return material.isLeased ? .aged : nil
        }
        let refresh = material.isLeased ? CompanionMirrorPacing.leasedRefresh
            : CompanionMirrorPacing.displayRefresh(of: name, records: displays, links: material.carriesLinks)
        return now.timeIntervalSince(saved) >= refresh ? .aged : nil
    }

    func persistMirrorLedger(now: Date, generation: UUID) async {
        guard let material = mirrorLedger.takeDue(now: now) else { return }
        let encoded = await Task.detached(priority: .utility) { try? PropertyListEncoder().encode(material) }.value
        guard let encoded, generation == connectionGeneration, !isDisconnecting else { return }
        CompanionMirrorLedger.store(encoded, in: defaults)
    }

    private func noteMaterial(
        _ batch: [CompanionEnvelope], materials: [String: CompanionMirrorMaterial], now: Date,
    ) {
        for item in batch where item.kind != .heartbeat {
            mirrorLedger.noteSaved(item.recordName, material: materials[item.recordName], now: now)
        }
    }

    /// What a full sync saved and removed. A question that was to wake the iPhone has done so; one
    /// refused while the save ran is saved again on the next tick, after its refusal.
    func noteUploads(saved: [CompanionEnvelope], removed: [String], woken: Set<String>) {
        for item in saved {
            uploaded[item.recordName] = item.payload
        }
        for name in removed {
            uploaded[name] = nil
        }
        mirrorLedger.forget(removed)
        wakingQuestions.subtract(woken.union(removed))
    }

    /// A refusal of an answer, a choice or a delegation decision lies in the state zone, which wakes
    /// no iPhone: its silent push is retired, as its saves spent the background pushes iOS grants
    /// the app. The question, still open, is saved again on the next tick, after the refusal; the
    /// silent push of that update has the phone read the refusal and report it, also in the
    /// background. A question gone meanwhile is removed as usual instead. A final receipt while the
    /// phone is not in front also rings, as a milestone (`queueReceiptNotice`, TC#59).
    func wakePhone(after result: CompanionCommandResult, now: Date = Date()) {
        queueReceiptNotice(for: result, now: now)
        guard result.outcome != .executed, let questionID = ledger.questionID(of: result.commandID) else { return }
        let name = "\(CompanionItemKind.question.rawValue).\(CompanionQuestion.stableID(for: questionID))"
        if uploaded[name] != nil {
            wakingQuestions.insert(name)
        }
    }
}
