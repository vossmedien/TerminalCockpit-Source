import Foundation

/// What a Codex thread runs, from its rollout: the last applied thread settings (model, effort,
/// service tier) or, before any, the last turn context. Read incrementally like the plan.
public actor CodexRuntimeReader {
    /// Explicit native settings only. A later turn never renews this observation's timestamp.
    public struct ServiceTierObservation: Equatable, Sendable {
        /// Nil means explicit JSON null; absent or malformed fields have no observation.
        public let tier: String?
        public let observedAt: Date?

        public init(tier: String?, observedAt: Date?) {
            self.tier = tier
            self.observedAt = observedAt
        }
    }

    public struct Runtime: Equatable, Sendable {
        public let model: String
        public let effort: String?
        /// "priority" is Codex's Fast mode.
        public let serviceTier: String?
        /// Native record time, absent when the rollout provides no trustworthy timestamp.
        public let appliedAt: Date?
        public let serviceTierObservation: ServiceTierObservation?

        public init(
            model: String, effort: String?, serviceTier: String?, appliedAt: Date? = nil,
            serviceTierObservation: ServiceTierObservation? = nil,
        ) {
            self.model = model
            self.effort = effort
            self.serviceTier = serviceTier
            self.appliedAt = appliedAt
            self.serviceTierObservation = serviceTierObservation
        }

        /// Only an explicit tier from this writer confirms Fast; missing or older tiers stay unknown.
        public func confirmedFast(since processStart: Date) -> Bool? {
            guard let observation = serviceTierObservation, let stamp = observation.observedAt,
                  stamp >= processStart else { return nil }
            switch observation.tier {
            case .some("priority"): return true
            case nil, .some("default"): return false
            default: return nil
            }
        }

        /// Conservative at the timestamp's precision: never round process birth backwards.
        public func wasObserved(since processStart: Date) -> Bool {
            appliedAt.map { $0 >= processStart } ?? false
        }

        public var isFast: Bool {
            serviceTier == "priority"
        }
    }

    public static let shared = CodexRuntimeReader()

    private struct Progress {
        var rollout: URL
        var offset: UInt64 = 0
        var remainder = Data()
        var runtime: Runtime?
    }

    private var progress: [String: Progress] = [:]

    public init() {}

    public func runtime(threadID: String, codexHome: URL) -> Runtime? {
        guard var state = progress[threadID]
            ?? SessionTokenLedger.findRollout(threadID: threadID, codexHome: codexHome).map({ Progress(rollout: $0) }),
            let handle = try? FileHandle(forReadingFrom: state.rollout)
        else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < state.offset {
            state = Progress(rollout: state.rollout)
        }
        try? handle.seek(toOffset: state.offset)
        let data = state.remainder + ((try? handle.readToEnd()) ?? Data())
        let complete = data.lastIndex(of: UInt8(ascii: "\n")).map { data.index(after: $0) } ?? data.startIndex
        if let latest = Self.lastRuntime(in: data[data.startIndex ..< complete], previous: state.runtime) {
            state.runtime = latest
        }
        state.remainder = Data(data[complete...])
        state.offset = size
        progress[threadID] = state
        return state.runtime
    }

    /// The newest record that says what runs; a turn context keeps the tier the settings named.
    static func lastRuntime(in data: Data, previous: Runtime?) -> Runtime? {
        var latestTurn: Runtime?
        let settingsMarker = Data("thread_settings_applied".utf8)
        let turnMarker = Data("\"turn_context\"".utf8)
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard line.range(of: settingsMarker) != nil
                || (latestTurn == nil && line.range(of: turnMarker) != nil),
                let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let payload = object["payload"] as? [String: Any]
            else { continue }
            let appliedAt = recordDate(object["timestamp"] as? String)
            if let settings = payload["thread_settings"] as? [String: Any], let model = settings["model"] as? String {
                return Runtime(
                    model: latestTurn?.model ?? model,
                    effort: latestTurn == nil ? settings["reasoning_effort"] as? String : latestTurn?.effort,
                    serviceTier: settings["service_tier"] as? String,
                    appliedAt: latestTurn == nil ? appliedAt : latestTurn?.appliedAt,
                    serviceTierObservation: tierObservation(
                        object,
                        payload: payload,
                        settings: settings,
                        at: appliedAt,
                    ),
                )
            }
            if latestTurn == nil, object["type"] as? String == "turn_context",
               let model = payload["model"] as? String {
                latestTurn = Runtime(
                    model: model, effort: payload["effort"] as? String,
                    serviceTier: previous?.serviceTier, appliedAt: appliedAt,
                    serviceTierObservation: previous?.serviceTierObservation,
                )
            }
        }
        return latestTurn
    }

    private static func tierObservation(
        _ record: [String: Any], payload: [String: Any], settings: [String: Any], at stamp: Date?,
    ) -> ServiceTierObservation? {
        guard record["type"] as? String == "event_msg",
              payload["type"] as? String == "thread_settings_applied",
              let value = settings["service_tier"] else { return nil }
        if value is NSNull {
            return ServiceTierObservation(tier: nil, observedAt: stamp)
        }
        guard let tier = value as? String else { return nil }
        return ServiceTierObservation(tier: tier, observedAt: stamp)
    }

    private static func recordDate(_ timestamp: String?) -> Date? {
        guard let timestamp else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: timestamp) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: timestamp)
    }
}
