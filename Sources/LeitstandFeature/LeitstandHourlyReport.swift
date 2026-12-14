import Foundation

/// Deterministic hourly efficiency and progress report served by the relay at `/api/report` (TC#322).
/// Shared by both the macOS app and the iOS Companion app; read-only. The numbers cost 0 LLM tokens; the
/// optional `narrative` (TC#339) is prose the relay derives from the hour's `cockpit_report` summaries.
public struct LeitstandHourlyReport: Codable, Equatable, Sendable {
    public struct Progress: Codable, Equatable, Sendable {
        public var done: Int
        public var implemented: Int
        public var accepted: Int
        public var closed: Int

        public init(done: Int, implemented: Int, accepted: Int, closed: Int) {
            self.done = done
            self.implemented = implemented
            self.accepted = accepted
            self.closed = closed
        }
    }

    public struct BurnPoint: Codable, Equatable, Sendable {
        public var timestamp: Double
        public var pp: Double
        public var done: Int

        private enum CodingKeys: String, CodingKey {
            case timestamp = "t", pp, done
        }

        public init(timestamp: Double, pp: Double, done: Int) {
            self.timestamp = timestamp
            self.pp = pp
            self.done = done
        }
    }

    public struct LimitSwitches: Codable, Equatable, Sendable {
        public var h1: Int
        public var h24: Int

        public init(h1: Int, h24: Int) {
            self.h1 = h1
            self.h24 = h24
        }
    }

    public struct ActiveModel: Codable, Equatable, Sendable {
        public var family: String
        public var provider: String?
        public var count: Int

        private enum CodingKeys: String, CodingKey {
            case family, provider, count = "n"
        }

        public init(family: String, provider: String? = nil, count: Int) {
            self.family = family
            self.provider = provider
            self.count = count
        }
    }

    public struct Models: Codable, Equatable, Sendable {
        public var active: [ActiveModel]

        public init(active: [ActiveModel] = []) {
            self.active = active
        }
    }

    public struct ProjectRow: Codable, Equatable, Sendable {
        public var project: String
        public var h1: Progress
        public var h24: Progress
        public var blocked: Int?

        public init(project: String, h1: Progress, h24: Progress, blocked: Int? = nil) {
            self.project = project
            self.h1 = h1
            self.h24 = h24
            self.blocked = blocked
        }
    }

    public struct Warning: Codable, Equatable, Sendable {
        public var kind: String
        public var pp: Double?
        public var share: Double?
        public var of: String?
        public var count: Int?

        private enum CodingKeys: String, CodingKey {
            case kind, pp, share, of, count = "n"
        }

        public init(
            kind: String,
            pp: Double? = nil,
            share: Double? = nil,
            of: String? = nil,
            count: Int? = nil,
        ) {
            self.kind = kind
            self.pp = pp
            self.share = share
            self.of = of
            self.count = count
        }

        public var summaryText: String {
            if kind == "burn", let pp {
                let value = pp.formatted(.number.precision(.fractionLength(0 ... 1)))
                return "\(value) % Kontingent verbraucht ohne Abschluss in der letzten Std."
            }
            if kind == "opus", let share, let count {
                let pct = Int((share * 100).rounded())
                let scope = of == "active" ? "laufenden Sessions" : "Sessions in 24 Std."
                return "\(pct) % der \(count) \(scope) laufen auf Opus."
            }
            if kind == "workerHung" {
                let count = count ?? 1
                return count == 1 ? "1 Worker hängt (15 Min. ohne Zeile im laufenden Turn)."
                    : "\(count) Worker hängen (15 Min. ohne Zeile im laufenden Turn)."
            }
            if kind == "inWorkReleased" {
                let count = count ?? 1
                return "\(count) Ticket\(count == 1 ? "" : "s") ohne Worker aus „In Arbeit“ zurück auf „Bereit“."
            }
            if kind == "deployFailed" {
                let owner = of.map { " (\($0))" } ?? ""
                return "\(count ?? 1) VPS-Deploy\((count ?? 1) == 1 ? "" : "s") in 24 Std. fehlgeschlagen\(owner)."
            }
            return kind
        }
    }

    public var samples: [Double]
    public var at: Double?
    public var stale: Bool?
    public var burn: [BurnPoint]
    public var limitSwitches: LimitSwitches
    public var models: Models?
    public var projects: [ProjectRow]
    public var warnings: [Warning]
    public var narrative: Narrative?
    /// VPS deploys of the last hour and day (TC#420); optional so older relays keep decoding.
    public var deploys: Deploys?

    public var sampledAt: Date? {
        at.map { Date(timeIntervalSince1970: $0 / 1000) }
    }

    public var isStale: Bool {
        stale == true
    }

    public var burn1h: Double {
        burn.last?.pp ?? 0
    }

    public var done1h: Int {
        projects.reduce(0) { $0 + $1.h1.done }
    }

    public var done24h: Int {
        projects.reduce(0) { $0 + $1.h24.done }
    }

    public var implemented1h: Int {
        projects.reduce(0) { $0 + $1.h1.implemented }
    }

    public var implemented24h: Int {
        projects.reduce(0) { $0 + $1.h24.implemented }
    }

    public var activeModelTotals: [(family: String, count: Int)] {
        let grouped = Dictionary(grouping: models?.active ?? [], by: \.family)
        return grouped.map { ($0.key, $0.value.reduce(0) { $0 + $1.count }) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.family < $1.family }
    }

    /// Resolves `/api/report` from a relay or dashboard address; rejects plain HTTP outside localhost.
    public static func reportURL(from address: String?) -> URL? {
        guard let address, var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host, !host.isEmpty
        else { return nil }
        let isLocal = ["127.0.0.1", "localhost"].contains(host)
        switch parts.scheme {
        case "https", "wss": parts.scheme = "https"
        case "http" where isLocal, "ws" where isLocal: parts.scheme = "http"
        default: return nil
        }
        parts.path = "/api/report"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}
