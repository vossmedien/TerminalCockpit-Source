import Foundation

/// VPS deploys in the hourly report (TC#420). The relay carries them from `/var/log/vps-rollouts.jsonl`
/// (written by `vps-rollout-lock`: owner, exit code, end time, duration; never a command line or a value).
public extension LeitstandHourlyReport {
    struct Deploys: Codable, Equatable, Sendable {
        public var h1: [Deploy]
        public var h24: [Deploy]

        public init(h1: [Deploy] = [], h24: [Deploy] = []) {
            self.h1 = h1
            self.h24 = h24
        }

        /// A malformed block never hides the report's numbers.
        public init(from decoder: any Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            h1 = (container.flatMap { try? $0.decodeIfPresent([LossyDeploy].self, forKey: .h1) } ?? [])
                .compactMap(\.deploy)
            h24 = (container.flatMap { try? $0.decodeIfPresent([LossyDeploy].self, forKey: .h24) } ?? [])
                .compactMap(\.deploy)
        }

        public var failed24: [Deploy] {
            h24.filter { !$0.succeeded }
        }

        public var isEmpty: Bool {
            h24.isEmpty && h1.isEmpty
        }
    }

    struct Deploy: Codable, Equatable, Sendable {
        public var project: String
        public var owner: String
        public var rc: Int
        public var durationSeconds: Int
        /// End of the rollout, milliseconds since 1970 (like the report's other timestamps).
        public var at: Double

        private enum CodingKeys: String, CodingKey {
            case project, owner, rc, durationSeconds = "durS", at
        }

        public init(project: String, owner: String, rc: Int, durationSeconds: Int, at: Double) {
            self.project = project
            self.owner = owner
            self.rc = rc
            self.durationSeconds = durationSeconds
            self.at = at
        }

        public var succeeded: Bool {
            rc == 0
        }

        public var endedAt: Date {
            Date(timeIntervalSince1970: at / 1000)
        }

        /// "mm:ss" below an hour, otherwise "h:mm:ss".
        public var durationText: String {
            let total = max(0, durationSeconds)
            return total >= 3600
                ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
                : String(format: "%d:%02d", total / 60, total % 60)
        }

        /// One line for the cards, e.g. "projectx · ok · 3:12 · 14:05".
        public var lineText: String {
            let time = endedAt.formatted(date: .omitted, time: .shortened)
            return "\(project) · \(succeeded ? "ok" : "fehlgeschlagen (rc \(rc))") · \(durationText) · \(time)"
        }
    }
}

public extension LeitstandHourlyReport.Deploys {
    /// Summary for the compact stats row: "1 h: 2 · 24 h: 5", plus failures when there are any.
    var summaryText: String {
        let failed = failed24.count
        return "\(h1.count) (24 h: \(h24.count))" + (failed > 0 ? " · \(failed) fehlgeschlagen" : "")
    }
}

/// One deploy that fails to decode must not drop its neighbours.
private struct LossyDeploy: Decodable {
    let deploy: LeitstandHourlyReport.Deploy?

    init(from decoder: any Decoder) throws {
        deploy = try? LeitstandHourlyReport.Deploy(from: decoder)
    }
}

/// Reads `vps-rollouts.jsonl` lines (`{"ts_end","owner","project","rc","dur_s"}`, seconds) into deploys.
/// Lines that are not valid or lack owner and rc are skipped; the Mac probe uses this on the SSH `tail`.
public enum VPSRolloutLog {
    public static func deploys(fromJSONL text: String, now: Date) -> LeitstandHourlyReport.Deploys {
        struct Line: Decodable {
            // swiftlint:disable:next identifier_name
            var ts_end: Double?
            var owner: String?
            var project: String?
            var rc: Int?
            // swiftlint:disable:next identifier_name
            var dur_s: Double?
        }
        var all: [LeitstandHourlyReport.Deploy] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            guard let data = raw.data(using: .utf8), let line = try? JSONDecoder().decode(Line.self, from: data),
                  let owner = line.owner, !owner.isEmpty, let rc = line.rc, let end = line.ts_end
            else { continue }
            all.append(.init(
                project: line.project.flatMap { $0.isEmpty ? nil : $0 } ?? owner.split(separator: "-").first
                    .map(String.init) ?? owner,
                owner: owner, rc: rc, durationSeconds: Int(line.dur_s ?? 0), at: end * 1000,
            ))
        }
        let nowSeconds = now.timeIntervalSince1970
        let h24 = all.filter { $0.at / 1000 > nowSeconds - 24 * 3600 && $0.at / 1000 <= nowSeconds + 60 }
            .sorted { $0.at > $1.at }
        return .init(h1: h24.filter { $0.at / 1000 > nowSeconds - 3600 }, h24: h24)
    }

    /// `deployFailed` warning for the failures of the last 24 hours, newest owner named.
    public static func warning(for deploys: LeitstandHourlyReport.Deploys) -> LeitstandHourlyReport.Warning? {
        let failed = deploys.failed24
        return failed.isEmpty ? nil : .init(kind: "deployFailed", of: failed.first?.owner, count: failed.count)
    }
}

/// Area `deploys` (TC#420): what the Mac's read-only probe of the VPS rollout log delivers to the relay.
/// Row `probe` says whether the log could be read, so an unreadable log never claims "no deploys".
public struct LeitstandDeployProbeRow: LeitstandRow {
    public let id = "probe"
    public var ok: Bool

    public init(ok: Bool) {
        self.ok = ok
    }
}

/// One rollout as the relay's `DeployRow` (CockpitWeb protocol/src/index.ts): names, exit code, seconds, end in ms.
public struct LeitstandDeployRow: LeitstandRow {
    public let id: String
    public var project: String
    public var owner: String
    public var rc: Int
    public var durS: Int
    public var at: Double

    /// `id` separates rollouts of one owner that end in the same second (`date +%s` has no finer unit).
    public init(_ deploy: LeitstandHourlyReport.Deploy, id: String? = nil) {
        self.id = id ?? "\(Int(deploy.at))-\(deploy.owner)-\(deploy.rc)-\(deploy.durationSeconds)"
        project = deploy.project
        owner = deploy.owner
        rc = deploy.rc
        durS = deploy.durationSeconds
        at = deploy.at
    }
}

public extension VPSRolloutLog {
    /// Rows of the last 24 hours plus the probe row. `text == nil` means the read failed.
    static func rows(fromJSONL text: String?, now: Date) -> [any LeitstandRow] {
        guard let text else { return [LeitstandDeployProbeRow(ok: false)] }
        let deploys = Self.deploys(fromJSONL: text, now: now)
        var seen: [String: Int] = [:]
        let rows = deploys.h24.map { deploy -> LeitstandDeployRow in
            let row = LeitstandDeployRow(deploy)
            let count = seen[row.id, default: 0]
            seen[row.id] = count + 1
            return count == 0 ? row : LeitstandDeployRow(deploy, id: "\(row.id)#\(count)")
        }
        return [LeitstandDeployProbeRow(ok: true)] + rows
    }
}
