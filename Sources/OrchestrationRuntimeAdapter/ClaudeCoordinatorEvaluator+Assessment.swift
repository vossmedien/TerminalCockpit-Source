import CoreDomain
import Foundation
import OrchestrationFeature

extension ClaudeCoordinatorEvaluator {
    func recordAssessment(_ result: Decoded, model: OrchestrationModelSelection) -> OrchestrationAssessment {
        cumulativeTokens += result.usage.total
        cumulativeUsage += result.usage
        return OrchestrationAssessment(
            threadID: runThreadID, findings: result.findings, tokensUsed: cumulativeTokens,
            reply: result.reply, usage: cumulativeUsage, model: result.model ?? model.model,
        )
    }

    /// TC#155c: sorted keys. Claude Code sends the schema as a tool ahead of the system prompt, so a key order
    /// that changes per run (dictionaries) gave every run a new cache prefix and a new session key.
    func evaluationSchema() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(CodexOrchestrationRuntime.assessmentSchema)
        guard let schema = String(data: encoded, encoding: .utf8) else {
            throw OrchestrationError.invalidAssessment
        }
        return schema
    }
}

/// TC#155: one usage line per run, so a 1 h measurement can tell per call whether the cached prefix was read
/// and, if not, why. Across runs only the prefix (tools and system prompt) can be read from the cache: each run
/// is a fresh process, so the message is written to the cache but never read back by the next run.
extension ClaudeCoordinatorEvaluator {
    struct CachePrefix: Equatable {
        let fingerprint: String
        let at: Date
        let ttl: TimeInterval
    }

    enum CacheOutcome: String {
        case hit
        /// No earlier run of this kind since the app started.
        case firstInRun = "first_in_run"
        case prefixChanged = "prefix_changed"
        case ttlExpired = "ttl_expired"
        case unexplained
    }

    /// FNV-1a over everything but the message: stable across app runs, unlike Swift's seeded `Hasher`.
    static func prefixFingerprint(_ arguments: [String]) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in arguments.joined(separator: "\u{0}").utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return String(format: "%016llx", hash)
    }

    /// `now` is the run's start. A run of several requests (a chat that read files) reads its own writes, so its
    /// summed cacheRead proves nothing; its outcome follows from fingerprint and gap alone.
    static func cacheOutcome(
        cacheRead: Int, turns: Int? = nil, fingerprint: String, previous: CachePrefix?, now: Date,
    ) -> CacheOutcome {
        let ownReads = (turns ?? 1) > 1
        guard cacheRead == 0 || ownReads else { return .hit }
        guard let previous else { return .firstInRun }
        if previous.fingerprint != fingerprint {
            return .prefixChanged
        }
        if now.timeIntervalSince(previous.at) > previous.ttl {
            return .ttlExpired
        }
        return ownReads ? .hit : .unexplained
    }

    /// `access` counts as reads only with a folder, as in `arguments`: otherwise the prefix is the assessments'.
    /// TC#155c: also names the call's trigger, its session (resumed or why a new one started) and the size of
    /// the message sent, so a measurement can show that no call ran without an event.
    func logCacheUse(
        _ result: Decoded, fingerprint: String, access: ClaudeCoordinatorReadAccess?, started now: Date,
        plan: CoordinatorSessionPlan,
    ) {
        let reads = access.map { !$0.directories.isEmpty } ?? false
        let usage = result.usage
        let previous = cachePrefixes[reads]
        let outcome = Self.cacheOutcome(
            cacheRead: usage.cachedInput, turns: result.turns, fingerprint: fingerprint, previous: previous, now: now,
        )
        let gap = previous.map { String(Int(now.timeIntervalSince($0.at))) } ?? "-"
        let written = result.cacheTTL.map { String(Int($0)) } ?? "-"
        let session = plan.id.map { String($0.uuidString.prefix(8)).lowercased() } ?? "-"
        let delta = plan.delta.map { "+\($0.added)~\($0.changed)=\($0.unchanged)-\($0.removed)" } ?? "full"
        Self.log.notice(
            """
            claude coordinator usage: kind \(reads ? "chat" : "assessment", privacy: .public) \
            prefix \(fingerprint, privacy: .public) input \(usage.input) cacheRead \(usage.cachedInput) \
            cacheCreation \(usage.cacheWrite) ttl \(written, privacy: .public) gap_s \(gap, privacy: .public) \
            turns \(result.turns ?? 0) cache \(outcome.rawValue, privacy: .public) \
            trigger \(plan.trigger ?? "-", privacy: .public) session \(session, privacy: .public) \
            start \(plan.start.rawValue, privacy: .public) run \(plan.runs + 1) message_chars \(plan.message.count) \
            delta \(delta, privacy: .public)
            """,
        )
        let ttlSeconds = result.cacheTTL ?? previous?.ttl ?? 300
        cachePrefixes[reads] = CachePrefix(fingerprint: fingerprint, at: now, ttl: ttlSeconds)
    }
}

/// Claude Code writes the cache for 1 h on a subscription within its limits, for 5 min otherwise.
struct ClaudePrintCacheWrites: Decodable {
    let oneHour: Int?
    let fiveMinutes: Int?

    enum CodingKeys: String, CodingKey {
        case oneHour = "ephemeral_1h_input_tokens"
        case fiveMinutes = "ephemeral_5m_input_tokens"
    }

    /// Diagnostics only: an unexpected shape never rejects the assessment.
    init(from decoder: any Decoder) {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        oneHour = (try? container?.decodeIfPresent(Int.self, forKey: .oneHour)) ?? nil
        fiveMinutes = (try? container?.decodeIfPresent(Int.self, forKey: .fiveMinutes)) ?? nil
    }

    var ttl: TimeInterval? {
        if oneHour ?? 0 > 0 {
            return 3600
        }
        return fiveMinutes ?? 0 > 0 ? 300 : nil
    }
}
