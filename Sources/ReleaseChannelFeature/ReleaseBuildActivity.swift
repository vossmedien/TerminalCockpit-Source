import Foundation

/// What a `building` candidate really does (TC#43): waiting for build capacity or building. The build
/// script writes `buildWaiting`/`buildRunning` JSON lines into the candidate's build log; the last one
/// wins. A wait names the unmet condition, the last measured values, their time and the wait's end.
public struct ReleaseBuildActivity: Equatable, Sendable {
    public enum State: String, Sendable {
        case waitingForCapacity
        case building
    }

    /// The last measurement of one host that refused the build.
    public struct Measurement: Equatable, Sendable {
        public let host: String
        public let cpuUsedPercent: Double
        public let memoryPressureLevel: Int
        public let diskFreeBytes: Int64?
        public let measuredAt: Date?
        public let reason: String?
    }

    public let state: State
    public let phase: String?
    public let host: String?
    /// The unmet admission condition, e.g. `memory pressure warning (level 2)`.
    public let condition: String?
    public let measurements: [Measurement]
    public let measuredAt: Date?
    public let waitUntil: Date?
    /// `TERMINAL_COCKPIT_CAPACITY_WAIT_MINUTES` for host admission, `phase` for a worker's phase wait.
    public let waitLimit: String?

    /// Only the log's tail is read; the activity lines repeat at least once a minute while waiting.
    static let tailBytes = 256 * 1024

    /// The activity of the candidate's running build, or nil when it is not building or logged none.
    public static func current(_ candidate: ReleaseCandidate?) -> ReleaseBuildActivity? {
        guard let candidate, candidate.phase == .building, let build = candidate.build, build.finishedAt == nil,
              let handle = FileHandle(forReadingAtPath: build.logPath) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let truncated = size > UInt64(tailBytes)
        try? handle.seek(toOffset: truncated ? size - UInt64(tailBytes) : 0)
        guard var data = try? handle.readToEnd() else { return nil }
        // A cut tail may start inside a line or a UTF-8 sequence; only whole lines count.
        if truncated, let newline = data.firstIndex(of: 0x0A) {
            data = data[data.index(after: newline)...]
        }
        guard let log = String(bytes: data, encoding: .utf8) else { return nil }
        return parse(log: log)
    }

    /// The last `buildWaiting` or `buildRunning` line of a build log.
    public static func parse(log: String) -> ReleaseBuildActivity? {
        for line in log.split(separator: "\n").reversed() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("{\"buildWaiting\"") || text.hasPrefix("{\"buildRunning\""),
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { continue }
            if let waiting = object["buildWaiting"] as? [String: Any] {
                return ReleaseBuildActivity(.waitingForCapacity, waiting)
            }
            if let running = object["buildRunning"] as? [String: Any] {
                return ReleaseBuildActivity(.building, running)
            }
        }
        return nil
    }

    init(_ state: State, _ object: [String: Any]) {
        self.state = state
        phase = object["phase"] as? String
        host = object["host"] as? String
        condition = object["reason"] as? String
        measurements = (object["measurements"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let host = entry["host"] as? String, let cpu = (entry["cpuUsedPercent"] as? NSNumber)?.doubleValue,
                  let level = (entry["memoryPressureLevel"] as? NSNumber)?.intValue else { return nil }
            return Measurement(
                host: host, cpuUsedPercent: cpu, memoryPressureLevel: level,
                diskFreeBytes: (entry["diskFreeBytes"] as? NSNumber)?.int64Value,
                measuredAt: Self.date(entry["measuredAt"]), reason: entry["reason"] as? String,
            )
        }
        measuredAt = Self.date(object["measuredAt"])
        waitUntil = Self.date(object["waitUntil"])
        waitLimit = object["waitLimit"] as? String
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    /// One German line for the release status and the release view.
    public func summary(timeZone: TimeZone = .current) -> String {
        guard state == .waitingForCapacity else {
            return "baut" + (phase.map { ": \($0)" } ?? "") + (host.map { " auf \($0)" } ?? "")
        }
        var parts = ["wartet auf Kapazität" + (condition.map { ": \($0)" } ?? "")]
        parts += measurements.map(\.text)
        if let measuredAt {
            parts.append("gemessen \(Self.clock(measuredAt, timeZone))")
        }
        if let waitUntil {
            parts.append("Frist bis \(Self.clock(waitUntil, timeZone))")
        }
        return parts.joined(separator: " · ")
    }

    /// Status JSON for `cockpit_release_status`; dates as ISO 8601 like the rest of the channel.
    public func jsonObject(timeZone: TimeZone = .current) -> [String: Any] {
        var object: [String: Any] = ["state": state.rawValue, "summary": summary(timeZone: timeZone)]
        object["phase"] = phase
        object["host"] = host
        object["condition"] = condition
        object["measuredAt"] = measuredAt?.ISO8601Format()
        object["waitUntil"] = waitUntil?.ISO8601Format()
        object["waitLimit"] = waitLimit
        if !measurements.isEmpty {
            object["measurements"] = measurements.map { entry in
                var value: [String: Any] = [
                    "host": entry.host, "cpuUsedPercent": entry.cpuUsedPercent,
                    "memoryPressureLevel": entry.memoryPressureLevel,
                ]
                value["diskFreeBytes"] = entry.diskFreeBytes
                value["measuredAt"] = entry.measuredAt?.ISO8601Format()
                value["reason"] = entry.reason
                return value
            }
        }
        return object
    }

    private static func clock(_ date: Date, _ timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

extension ReleaseBuildActivity.Measurement {
    /// `Inhouse: CPU 45 %, Speicherdruck Stufe 2, 40.0 GiB frei`.
    var text: String {
        var values = [String(format: "CPU %.0f %%", cpuUsedPercent), "Speicherdruck Stufe \(memoryPressureLevel)"]
        if let diskFreeBytes {
            values.append(String(format: "%.1f GiB frei", Double(diskFreeBytes) / 1_073_741_824))
        }
        return "\(host): " + values.joined(separator: ", ")
    }
}
