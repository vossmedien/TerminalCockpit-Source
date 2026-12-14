import AutomationDomain
import Foundation

extension SchedulingController {
    func claim(_ action: ScheduledAction, now: Date) async throws {
        guard let due = action.nextRunAt, action.status == .active else { return }
        let isLate = now.timeIntervalSince(due) > Double(action.deliveryWindowSeconds)
        var occurrence = due
        var status = ScheduledRun.Status.claimed
        var reason: String?
        if isLate {
            switch action.missedPolicy {
            case .skip:
                status = .missed
                reason = "Verpasster Termin wurde gemäß Plan übersprungen."
            case .ask:
                status = .missed
                reason = "Termin verpasst. Du kannst den Auftrag ausdrücklich jetzt ausführen."
            case .latestOnce:
                occurrence = try action.rule.latest(
                    onOrBefore: min(now, action.endsAt ?? now), notBefore: action.startsAt,
                    timeZoneID: action.timeZoneID,
                ) ?? due
                reason = "Letzten verpassten Termin einmal nachgeholt."
            }
        }
        var run = ScheduledRun(schedule: action, scheduledAt: occurrence, claimedAt: now, status: status)
        run.reason = reason
        let next = try action.next(after: max(now, occurrence))
        guard try await persistence.claimScheduledRun(run, advancingTo: next, ownerID: ownerID) else { return }
        try await publish(run)
        if !run.status.isTerminal {
            try await process(run, now: now)
        }
    }

    func reconcilePending(now: Date) async throws {
        let pending = try await persistence.scheduledRuns(scheduleID: nil, unfinishedOnly: true, limit: 200)
        for run in pending {
            if Task.isCancelled {
                return
            }
            try await process(run, now: now)
        }
    }

    func process(_ run: ScheduledRun, now: Date) async throws {
        guard !run.status.isTerminal, !Task.isCancelled else { return }
        let action = run.actionSnapshot
        if run.receiptID != nil || [.sending, .queued, .deliveryUnknown, .accepted, .working, .resultSubmitted]
            .contains(run.status) {
            let result = await executor.reconcile(action, run: run)
            try await record(result, for: run, now: now)
            return
        }
        guard try await runCanStart(run, now: now) else { return }
        switch await executor.readiness(for: action, run: run) {
        case let .wait(reason): try await transition(run, status: .waiting, reason: reason, now: now)
        case let .reject(reason): try await transition(run, status: .failed, reason: reason, now: now)
        case .ready: try await sendReadyRun(run, now: now)
        }
    }

    private func runCanStart(_ run: ScheduledRun, now: Date) async throws -> Bool {
        let action = run.actionSnapshot
        guard let current = try await persistence.schedule(id: action.id),
              current.revision == run.scheduleRevision, current.status != .archived
        else {
            try await transition(
                run,
                status: .cancelled,
                reason: "Der geplante Auftrag wurde geändert oder entfernt.",
                now: now,
            )
            return false
        }
        guard current.status == .active || run.manualRequestID != nil else {
            try await transition(run, status: .waiting, reason: "Der Plan ist pausiert.", now: now)
            return false
        }
        let expiry = run.claimedAt.addingTimeInterval(Double(action.deliveryWindowSeconds))
        guard now <= expiry else {
            try await transition(
                run,
                status: .missed,
                reason: "Das erlaubte Zustellzeitfenster ist abgelaufen.",
                now: now,
            )
            return false
        }
        return true
    }

    private func sendReadyRun(_ run: ScheduledRun, now: Date) async throws {
        let action = run.actionSnapshot
        guard !Task.isCancelled else { return }
        if let selection = action.mailSelection, run.resolvedMail == nil {
            try await prepareMail(selection, for: run, now: now)
            return
        }
        let sending = try await transition(run, status: .sending, reason: nil, now: now)
        if Task.isCancelled {
            try await transition(
                sending,
                status: .cancelled,
                reason: "Ausführung vor dem Versand gestoppt.",
                now: Date(),
            )
            return
        }
        let result = await executor.deliver(action, run: sending)
        try await record(result, for: sending, now: Date())
    }

    private func prepareMail(_ selection: ScheduledMailSelection, for run: ScheduledRun, now: Date) async throws {
        guard let mailResolver else {
            try await transition(
                run,
                status: .waiting,
                reason: "Die gewählte Mailquelle ist nicht verbunden.",
                now: now,
            )
            return
        }
        let message: MailMessageSnapshot
        do {
            message = try await mailResolver.resolve(selection)
            guard message.contentAvailability == .available, message.body != nil else {
                throw AutomationStoreError.invalidInput("Mailinhalt ist nicht lokal verfügbar.")
            }
            if let request = run.actionSnapshot.mailWorkRequest,
               message.reference != request.message.reference {
                throw AutomationStoreError.identityConflict
            }
        } catch let error as AutomationStoreError {
            if case .revisionConflict = error {
                throw error
            }
            try await transition(run, status: .waiting, reason: error.localizedDescription, now: Date())
            return
        } catch {
            try await transition(
                run,
                status: .waiting,
                reason: "Mail konnte nicht gelesen werden. Quelle und Berechtigungen prüfen.",
                now: Date(),
            )
            return
        }
        guard var prepared = try await dedupedMailRun(selection, message: message, run: run) else { return }
        prepared.resolvedMail = run.actionSnapshot.mailWorkRequest?.message ?? message
        prepared.updatedAt = Date()
        prepared.revision += 1
        try await persistence.saveScheduledRun(prepared, expectedRevision: run.revision)
        // Lookup may have awaited Mail or a permission dialog. Recheck current plan and readiness afterward.
        try await process(prepared, now: Date())
    }

    /// Nil when the run ended because its mail was already handled; a reply is marked on the run.
    private func dedupedMailRun(
        _ selection: ScheduledMailSelection, message: MailMessageSnapshot, run: ScheduledRun,
    ) async throws -> ScheduledRun? {
        var prepared = run
        switch try await mailDedupe(selection, message: message, run: run) {
        case let .alreadyHandled(previous):
            let date = previous.scheduledAt.formatted()
            try await transition(
                run, status: .cancelled,
                reason: "Diese Mail hat bereits der Lauf vom \(date) bearbeitet; keine zweite Umsetzung.", now: Date(),
            )
            return nil
        case let .reply(original):
            let subject = original.subject.isEmpty ? "ohne Betreff" : original.subject
            prepared.reason = "Neue Antwort auf die bereits bearbeitete Mail „\(subject)“."
            return prepared
        case .deliver:
            return prepared
        }
    }

    /// Only a recurring "newest mail" check is deduplicated; an explicit run or message stays the user's choice.
    private func mailDedupe(
        _ selection: ScheduledMailSelection, message: MailMessageSnapshot, run: ScheduledRun,
    ) async throws -> ScheduledMailDedupe.Decision {
        guard case .latest = selection, run.manualRequestID == nil else { return .deliver }
        let earlier = try await persistence.scheduledRuns(scheduleID: run.scheduleID, unfinishedOnly: false, limit: 200)
        return ScheduledMailDedupe.decision(for: message, run: run, earlier: earlier)
    }
}
