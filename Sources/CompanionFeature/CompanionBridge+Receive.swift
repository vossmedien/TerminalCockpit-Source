import CompanionAPI
import Foundation
import OSLog

@MainActor
public extension CompanionBridge {
    /// The zones exist, so `receive` reads without preparing first.
    var isReadyToReceive: Bool {
        isPrepared
    }

    /// Reads and starts the iPhone's commands apart from the mirror. In one tick a command waited for
    /// the snapshot, the encoding and every write, seconds each, and the writes grew under load. It
    /// prepares the zones itself, so the first command after a start does not wait for the first mirror
    /// pass either (TC#59). The report feeds the read cadence (`CockpitCompanionReceivePacer`).
    @discardableResult
    func receive(
        level: CompanionAccessLevel, now: Date = Date(), execute: @escaping CompanionCommandExecutor,
        executeVoice: CompanionVoiceExecutor? = nil, executeBound: CompanionCommandExecutor? = nil,
    ) async -> CompanionReceiveReport {
        guard level != .off, !isReceiving, !isDisconnecting else { return receiveReport(admitted: 0, now: now) }
        // Still waiting out an earlier Retry-After: no new refusal, the pacer already rests for it.
        guard now >= receiveResumesAt else { return receiveReport(admitted: 0, now: now) }
        isReceiving = true
        fastPublishCount += 1
        defer {
            isReceiving = false
            fastPublishCount -= 1
            if fastPublishCount == 0 {
                fastPublishWaiters.forEach { $0.resume() }
                fastPublishWaiters.removeAll()
            }
        }
        let generation = connectionGeneration, admittedBefore = phoneLink.admitted
        var failure: Error?
        do {
            if !isPrepared {
                try await transport.prepare(subscriptions: [.silent(.phone)])
                if generation == connectionGeneration {
                    isPrepared = true
                }
            }
        } catch { failure = error }
        if failure == nil, isPrepared {
            failure = await receiveCommands(
                level: level, now: now, execute: execute, executeVoice: executeVoice, executeBound: executeBound,
            )
        }
        let admitted = phoneLink.admitted - admittedBefore
        guard generation == connectionGeneration else { return receiveReport(admitted: admitted, now: now) }
        scheduleCommandFlush()
        if let failure {
            lastError = failure.localizedDescription
        }
        let refused = failure.flatMap { Self.isBusy($0) ? Self.retryAfter(of: $0) ?? 0 : nil }
        return receiveReport(admitted: admitted, now: now, refusedFor: refused)
    }
}

extension CompanionBridge {
    func receiveReport(admitted: Int, now: Date, refusedFor: TimeInterval? = nil) -> CompanionReceiveReport {
        CompanionReceiveReport(
            admittedCommands: admitted, presentUntil: phoneLink.isPresent(at: now) ? phoneLink.presentUntil : nil,
            refusedFor: refusedFor,
        )
    }

    func receiveCommands(
        level: CompanionAccessLevel, now: Date, execute: @escaping CompanionCommandExecutor,
        executeVoice: CompanionVoiceExecutor?, executeBound: CompanionCommandExecutor?,
    ) async -> Error? {
        do {
            try await handleCommands(
                level: level, now: now, execute: boundExecutor(execute, executeBound: executeBound),
                executeVoice: executeVoice,
            )
            return nil
        } catch {
            let code = (error as NSError).code
            if let wait = Self.retryAfter(of: error) {
                receiveResumesAt = now.addingTimeInterval(wait)
            }
            Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "companion-receive")
                .error("phone changes failed: \(String(reflecting: type(of: error)), privacy: .public), code \(code)")
            return error
        }
    }

    func handleCommands(
        level: CompanionAccessLevel, now: Date, execute: @escaping CompanionCommandExecutor,
        executeVoice: CompanionVoiceExecutor?,
    ) async throws {
        let generation = connectionGeneration
        guard case let .token(since) = await changeTokens.load() else {
            Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "companion-receive")
                .error("phone change token unavailable; this tick reads nothing")
            return
        }
        guard generation == connectionGeneration, !isDisconnecting else { return }
        let changes = try await transport.changes(in: .phone, since: since)
        guard generation == connectionGeneration, !isDisconnecting else { return }
        notePresence(changes.items, now: now)
        let voice = try consumeVoiceRequests(changes.items, level: level, now: now, execute: executeVoice)
        let oldCommands = try consumeCommands(changes.items, level: level, now: now, execute: execute)
        guard generation == connectionGeneration, !isDisconnecting else { return }
        try await transport.save(voice.replies)
        guard generation == connectionGeneration, !isDisconnecting else { return }
        try await transport.delete(recordNames: voice.remove + oldCommands, in: .phone)
        guard generation == connectionGeneration, !isDisconnecting else { return }
        if changes.token != since {
            changeTokens.save(changes.token)
        }
    }
}
