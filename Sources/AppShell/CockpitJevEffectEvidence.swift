import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

enum CockpitJevEvidenceError: Error, Equatable {
    case loggerUnavailable, deskUnavailable, invalidLiveEvidence

    var message: String {
        switch self {
        case .loggerUnavailable:
            String(localized: "Jev-Wirkungsprotokoll nicht verfügbar; Beleg nicht gespeichert.", bundle: .main)
        case .deskUnavailable:
            String(localized: "Jev-Desk nicht verbunden; Wirkungsbeleg nicht gespeichert.", bundle: .main)
        case .invalidLiveEvidence:
            String(localized: "Jev-Ausführungsbeleg abgewiesen: Urteil war nicht live.", bundle: .main)
        }
    }
}

/// Metadata at a bounded gate. Eligibility is never a receipt of presentation or input delivery.
@MainActor
final class CockpitJevEffectEvidence {
    /// Runs the private desk operation; exposes neither its logger nor any mutable cache.
    static func persist(
        desk: CockpitDecisionDesk?,
        write: @escaping @Sendable (CockpitDecisionDesk) async throws -> Void,
        completion: @escaping @MainActor (CockpitJevEvidenceError?, String?) -> Void,
    ) -> Task<Void, Never>? {
        guard let desk else { completion(.deskUnavailable, nil); return nil }
        return Task {
            do {
                try await write(desk)
                await completion(nil, desk.failure)
            } catch {
                completion(error as? CockpitJevEvidenceError ?? .loggerUnavailable, nil)
            }
        }
    }

    private struct Identity: Hashable {
        let kind: String
        let key: String
    }

    private var observations: [Identity: DecisionEffect] = [:]

    func observe(
        key: String, kind: DecisionEffect.Kind, status: DecisionEffect.Status,
        reason: DecisionEffect.Reason, operationID: UUID? = nil, at: Date = Date(),
    ) -> DecisionEffect? {
        let identity = Identity(kind: kind.rawValue, key: key)
        let prior = observations[identity]
        guard prior?.status != status || prior?.reason != reason else { return nil }
        let effect = DecisionEffect(
            operationID: prior?.operationID ?? operationID ?? UUID(), revision: (prior?.revision ?? 0) + 1,
            at: at, kind: kind, status: status, reason: reason,
        )
        observations[identity] = effect
        return effect
    }

    /// A new question/round uses a different key. Retire only instances known to have ended.
    func retain(keys: Set<String>) {
        observations = observations.filter { keys.contains($0.key.key) }
    }

    /// Only an earlier eligibility transition is observed here; the UI has not presented the question.
    func questionEligible(key: String, at: Date = Date()) -> DecisionEffect? {
        observe(key: key, kind: .questionPresented, status: .unknown, reason: .missingEvidence, at: at)
    }

    /// The judge withheld this specific turn's previously eligible question. This does not close a
    /// native question/approval and does not establish that the underlying session needs no user.
    func questionWithheld(key: String, at: Date = Date()) -> DecisionEffect? {
        observe(key: key, kind: .questionPresented, status: .prevented, reason: .confidencePassed, at: at)
    }

    /// Called only by the feature's post-filter all-skipped receipt, never from a proposed verdict.
    func skippedRound(key: UUID, at: Date = Date()) -> DecisionEffect? {
        observe(
            key: key.uuidString, kind: .coordinatorRoundSkipped, status: .applied,
            reason: .confidencePassed, operationID: key, at: at,
        )
    }
}

extension CockpitJev {
    func mode(_ site: DecisionSite, project: String) -> DecisionMode {
        guard desk != nil else { return .off }
        return settings.mode(for: site, project: project)
    }

    @discardableResult
    func recordEffect(_ record: DecisionRecord, effect: DecisionEffect) -> Task<Void, Never>? {
        guard effect.status != .applied || record.mode == .live else {
            reportEvidenceFailure(.invalidLiveEvidence)
            return nil
        }
        applyEffect(record.id, effect: effect)
        return persistEvidence { try await $0.recordEffect(record.id, effect: effect) }
    }

    /// Whether a live site still waits for its verdict, so today's behaviour does not act first.
    func isAwaiting(key: String, now: Date = Date()) -> Bool {
        guard cache[key] == nil, let asked = askedAt[key] else { return inFlight[key] == generation }
        return now.timeIntervalSince(asked) < Self.verdictWait
    }

    /// Drops cached verdicts of situations that are over.
    func forget(keysNotIn current: Set<String>) -> [[DecisionSite: DecisionRecord]] {
        let gone = cache.keys.filter { !current.contains($0) }
        let records = gone.compactMap { cache[$0] }
        for key in gone {
            cache[key] = nil
        }
        askedAt = askedAt.filter { current.contains($0.key) }
        return records
    }

    static func loadSettings(_ defaults: UserDefaults) -> DecisionSettings {
        guard let data = defaults.data(forKey: settingsKey),
              let settings = try? JSONDecoder().decode(DecisionSettings.self, from: data)
        else { return DecisionSettings() }
        return settings
    }
}
