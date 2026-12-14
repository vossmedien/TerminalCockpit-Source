import CompanionAPI
import CryptoKit
import Foundation
import VoiceConversationAPI

@MainActor
extension CompanionBridge {
    func consumeVoiceRequests(
        _ items: [CompanionEnvelope], level: CompanionAccessLevel, now: Date,
        execute: CompanionVoiceExecutor?,
    ) throws -> (replies: [CompanionEnvelope], remove: [String]) {
        var replies: [CompanionEnvelope] = []
        var remove: [String] = []
        for envelope in items where envelope.kind == .voiceRequest {
            guard let voice = try? envelope.decode(CompanionVoiceRequest.self),
                  envelope.id == voice.request.id.uuidString else { continue }
            let request = voice.request
            let authentication: CompanionPayloadAuthentication?
            do {
                authentication = try verifiedVoiceAuthentication(envelope)
                try protection?.validate(authentication, expiresAt: voice.expiresAt)
            } catch { remove.append(envelope.recordName); continue }
            if voiceLedger.conflicts(request, authentication: authentication) {
                // A reused UUID cannot replace the original result record.
                remove.append(envelope.recordName)
                continue
            }
            if !voiceLedger.isHealthy {
                let failed = VoiceBackendReply(
                    request: request, status: .failed,
                    text: "Zustellverlauf ist beschädigt. Kein Auftrag wurde gesendet.",
                )
                try replies.append(CompanionEnvelope.encode(CompanionVoiceReply(failed)))
                remove.append(envelope.recordName)
                continue
            }
            guard voiceJobs[request.id] == nil else { continue }
            if let prior = voiceLedger.begin(request, now: now, authentication: authentication) {
                voiceLedger.finish(prior)
            } else if let reason = voice.rejection(level: level, now: now) {
                voiceLedger.finish(.init(request: request, status: .rejected, text: reason))
            } else if let execute {
                protection?.bind(authentication, kind: .voiceRequest, expiresAt: voice.expiresAt)
                startVoiceJob(request, execute: execute)
            } else {
                voiceLedger.finish(.init(
                    request: request, status: .failed, text: "Sprachverbindung auf dem Mac nicht bereit.",
                ))
            }
        }
        return (replies, remove)
    }

    private func verifiedVoiceAuthentication(_ envelope: CompanionEnvelope) throws -> CompanionPayloadAuthentication? {
        switch envelope.origin {
        case .locallyEncoded: return nil
        case .legacyRecord: throw CompanionEnvelopeFailure.invalidIdentity
        case let .authenticated(authentication):
            guard authentication.requestID == UUID(uuidString: envelope.id),
                  authentication.payloadDigest == Data(SHA256.hash(data: envelope.payload)) else {
                throw CompanionEnvelopeFailure.invalidIdentity
            }
            return authentication
        }
    }

    /// Execution is independent of the CloudKit tick. The ledger was written before this task
    /// was created, so a crash leaves an uncertain result rather than a duplicate instruction.
    func startVoiceJob(_ request: VoiceBackendRequest, execute: @escaping CompanionVoiceExecutor) {
        let generation = connectionGeneration
        voiceJobs[request.id] = Task { [weak self] in
            guard let self, generation == connectionGeneration, !isDisconnecting else { return }
            let answer: VoiceBackendReply
            do {
                if let protection {
                    guard let permit = protection.permit(kind: .voiceRequest, id: request.id) else {
                        throw CompanionEnvelopeFailure.invalidIdentity
                    }
                    try permit.validate()
                }
                answer = await execute(request)
            } catch {
                answer = .init(request: request, status: .rejected, text: "Die Gerätefreigabe ist nicht mehr gültig.")
            }
            guard generation == connectionGeneration, !isDisconnecting else { return }
            voiceJobs[request.id] = nil
            protection?.release(kind: .voiceRequest, id: request.id)
            let verified = answer.matches(request) ? answer : VoiceBackendReply(
                request: request, status: .failed, text: "Antwort konnte dem Gespräch nicht zugeordnet werden.",
            )
            voiceLedger.finish(verified)
            scheduleVoiceFlush()
        }
    }

    /// Revoke before any suspension; cancelling a Task alone is not authorization revocation.
    func revokeAndCancelRemoteJobs() {
        commandReceipts.removeAll()
        fileReplies.removeAll()
        connectionGeneration = UUID()
        if let protection {
            do { try protection.revoke() } catch { recordVoiceFlushError(error) }
        }
        voiceJobs.values.forEach { $0.cancel() }
        voiceJobs.removeAll()
        commandJobs.values.forEach { $0.cancel() }
        commandJobs.removeAll()
    }

    func scheduleVoiceFlush() {
        guard !isDisconnecting else { return }
        voiceFlushRequested = true
        guard voiceFlushJob == nil else { return }
        let generation = connectionGeneration
        voiceFlushJob = Task { [weak self] in
            await self?.runVoiceFlush(generation: generation)
        }
    }

    private func runVoiceFlush(generation: UUID) async {
        while voiceFlushRequested, generation == connectionGeneration, !isDisconnecting {
            voiceFlushRequested = false
            do {
                try await drainVoiceReplies(generation: generation)
            } catch {
                if generation == connectionGeneration {
                    recordVoiceFlushError(error)
                }
                break
            }
        }
        voiceFlushJob = nil
        if voiceFlushRequested, generation == connectionGeneration, !isDisconnecting {
            scheduleVoiceFlush()
        }
    }

    private func drainVoiceReplies(generation: UUID) async throws {
        while generation == connectionGeneration, !isDisconnecting {
            guard let pending = voiceLedger.nextPending(excluding: Set(voiceJobs.keys)) else { break }
            switch pending {
            case let .publish(item):
                try await transport.save([CompanionEnvelope.encode(item)])
                guard generation == connectionGeneration, !isDisconnecting else { return }
                voiceLedger.markPublished(item.reply.requestID)
            case let .removeRequest(id):
                try await transport.delete(
                    recordNames: ["\(CompanionItemKind.voiceRequest.rawValue).\(id.uuidString)"], in: .phone,
                )
                guard generation == connectionGeneration, !isDisconnecting else { return }
                voiceLedger.markRequestRemoved(id)
            }
        }
        let expired = voiceLedger.expiredReplyIDs(now: Date())
        if !expired.isEmpty, generation == connectionGeneration, !isDisconnecting {
            try await transport.delete(
                recordNames: expired.map { "\(CompanionItemKind.voiceReply.rawValue).\($0.uuidString)" }, in: .state,
            )
            guard generation == connectionGeneration, !isDisconnecting else { return }
            voiceLedger.forgetExpired(expired)
        }
    }

    func recordVoiceFlushError(_ error: Error) {
        lastError = error.localizedDescription
    }

    func recordCommandFlushError(_ error: Error) {
        lastError = error.localizedDescription
    }
}
