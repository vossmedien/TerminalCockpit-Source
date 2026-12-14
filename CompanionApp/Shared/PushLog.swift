import CompanionAPI
import Foundation
import Network
import os

/// Bounded on-device timing diagnostics only. No project, question, message or reply text.
/// This is not a delivery journal and reading it never dispatches an instruction.
enum PushLog {
    struct Entry: Codable, Identifiable, Equatable {
        enum Kind: String, Codable {
            case push
            case answer
        }

        var id: Date {
            at
        }

        let kind: Kind
        let at: Date
        let askedAt: Date?
        /// Compatibility for the existing Settings row; never decoded or encoded.
        var project: String? {
            nil
        }
    }

    static let key = "companion.push-log"
    static let limit = 100

    static var defaults: UserDefaults {
        UserDefaults(suiteName: CompanionNotificationPrivacy.groupID) ?? .standard
    }

    static var entries: [Entry] {
        guard let data = defaults.data(forKey: key), let clean = sanitizedData(data),
              let entries = try? JSONDecoder().decode([Entry].self, from: clean) else { return [] }
        // Remove project names left by older versions without losing timing events.
        if clean != data {
            defaults.set(clean, forKey: key)
        }
        return entries
    }

    static func sanitizedData(_ data: Data) -> Data? {
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(Array(entries.suffix(limit)))
    }

    static func recordPush(_ question: CompanionQuestion?, at date: Date = Date()) {
        append(Entry(kind: .push, at: date, askedAt: question?.askedAt))
    }

    /// Preserve the app delegate's existing signature while discarding its project argument.
    static func recordAnswer(project _: String?, at date: Date = Date()) {
        append(Entry(kind: .answer, at: date, askedAt: nil))
    }

    private static func append(_ entry: Entry) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        if let data = try? encoder.encode(Array((entries + [entry]).suffix(limit))) {
            defaults.set(data, forKey: key)
        }
    }
}

/// The delivery measurement (TC#59): for every command this phone sent, the times of its way. Times of
/// the Mac (`macReadAt`, `sessionDeliveredAt`) against times of the phone (`createdAt`, `…VisibleAt`)
/// carry the clocks' offset. IDs, kinds and times only, never words; bounded, on this device.
extension PushLog {
    struct Delivery: Codable, Identifiable, Equatable {
        let commandID: UUID
        let action: String
        let createdAt: Date
        /// "wifi", "cellular" or "other" when it was sent.
        var network: String?
        var stage: String?
        var macReadAt: Date?
        var sessionDeliveredAt: Date?
        /// When this phone first showed the Mac's reading, and its final receipt.
        var readVisibleAt: Date?
        var finalVisibleAt: Date?
        /// The final receipt arrived while the app was not in front (a silent push).
        var finalInBackground: Bool?
        /// When a notification about it was shown.
        var noticeAt: Date?

        var id: UUID {
            commandID
        }
    }

    struct ColdStart: Codable, Equatable {
        let at: Date
        /// Reading and decoding the cache, off the main thread, until the first view has it.
        let cacheSeconds: Double
        /// From the process start until then.
        let sinceLaunch: Double?
        let records: Int
    }

    static let deliveriesKey = "companion.delivery-log"
    static let coldStartsKey = "companion.cold-start-log"
    static let deliveryLimit = 200

    static func deliveries(in defaults: UserDefaults = PushLog.defaults) -> [Delivery] {
        defaults.data(forKey: deliveriesKey).flatMap { try? JSONDecoder().decode([Delivery].self, from: $0) } ?? []
    }

    static func coldStarts(in defaults: UserDefaults = PushLog.defaults) -> [ColdStart] {
        defaults.data(forKey: coldStartsKey).flatMap { try? JSONDecoder().decode([ColdStart].self, from: $0) } ?? []
    }

    static func recordSent(
        _ command: CompanionCommand, network: String? = CompanionNetworkKind.current,
        in defaults: UserDefaults = PushLog.defaults,
    ) {
        updateDelivery(command.commandID, in: defaults) { entry in
            entry = entry ?? Delivery(
                commandID: command.commandID, action: command.action.rawValue, createdAt: command.createdAt,
                network: network,
            )
        }
    }

    /// Only for commands this phone logged when sending; the first sighting of each step counts.
    static func recordReceipt(
        _ receipt: CompanionDeliveryReceipt, visibleAt: Date, inBackground: Bool,
        in defaults: UserDefaults = PushLog.defaults,
    ) {
        updateDelivery(receipt.commandID, in: defaults) { entry in
            guard var delivery = entry else { return }
            delivery.stage = receipt.stage.rawValue
            delivery.macReadAt = receipt.macReadAt
            delivery.sessionDeliveredAt = receipt.sessionDeliveredAt ?? delivery.sessionDeliveredAt
            delivery.readVisibleAt = delivery.readVisibleAt ?? visibleAt
            if ![.read, .waiting].contains(receipt.stage), delivery.finalVisibleAt == nil {
                delivery.finalVisibleAt = visibleAt
                delivery.finalInBackground = inBackground
            }
            entry = delivery
        }
    }

    static func recordNotice(_ commandID: UUID, at date: Date, in defaults: UserDefaults = PushLog.defaults) {
        updateDelivery(commandID, in: defaults) { entry in
            guard entry?.noticeAt == nil else { return }
            entry?.noticeAt = date
        }
    }

    static func recordColdStart(
        cacheSeconds: Double, records: Int, sinceLaunch: Double?, at date: Date = Date(),
        in defaults: UserDefaults = PushLog.defaults,
    ) {
        let entry = ColdStart(at: date, cacheSeconds: cacheSeconds, sinceLaunch: sinceLaunch, records: records)
        let entries = Array((coldStarts(in: defaults) + [entry]).suffix(50))
        defaults.set(try? JSONEncoder().encode(entries), forKey: coldStartsKey)
    }

    static func clearMeasurements(in defaults: UserDefaults = PushLog.defaults) {
        defaults.removeObject(forKey: deliveriesKey)
        defaults.removeObject(forKey: coldStartsKey)
    }

    private static func updateDelivery(
        _ id: UUID, in defaults: UserDefaults, _ change: (inout Delivery?) -> Void,
    ) {
        var entries = deliveries(in: defaults)
        let index = entries.firstIndex { $0.commandID == id }
        var entry = index.map { entries[$0] }
        let before = entry
        change(&entry)
        guard entry != before, let entry else { return }
        if let index {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        defaults.set(try? JSONEncoder().encode(Array(entries.suffix(deliveryLimit))), forKey: deliveriesKey)
    }

    /// The measurement as CSV for the export in Settings: one line per command, then the cold starts.
    /// Durations in seconds; `read_s` and `delivered_s` run from the phone's clock to the Mac's.
    static func measurementCSV(deliveries: [Delivery], coldStarts: [ColdStart]) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func time(_ date: Date?) -> String {
            date.map(iso.string(from:)) ?? ""
        }
        func span(_ from: Date?, _ to: Date?) -> String {
            guard let from, let to else { return "" }
            return String(format: "%.3f", to.timeIntervalSince(from))
        }
        let header = [
            "commandID", "action", "network", "createdAt", "macReadAt", "sessionDeliveredAt", "stage",
            "readVisibleAt", "finalVisibleAt", "finalInBackground", "noticeAt", "read_s", "delivered_s",
            "receiptVisibleAfterDelivery_s", "noticeAfterDelivery_s",
        ]
        var lines = [header.joined(separator: ",")]
        for entry in deliveries {
            let delivered = entry.sessionDeliveredAt
            lines.append([
                entry.commandID.uuidString, entry.action, entry.network ?? "", time(entry.createdAt),
                time(entry.macReadAt), time(delivered), entry.stage ?? "", time(entry.readVisibleAt),
                time(entry.finalVisibleAt), entry.finalInBackground.map { $0 ? "1" : "0" } ?? "",
                time(entry.noticeAt), span(entry.createdAt, entry.macReadAt), span(entry.createdAt, delivered),
                span(delivered, entry.finalVisibleAt), span(delivered, entry.noticeAt),
            ].joined(separator: ","))
        }
        lines.append("")
        lines.append("coldStartAt,cacheSeconds,sinceLaunchSeconds,records")
        for start in coldStarts {
            lines.append([
                time(start.at), String(format: "%.3f", start.cacheSeconds),
                start.sinceLaunch.map { String(format: "%.3f", $0) } ?? "", String(start.records),
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Seconds since this process started, from the kernel; nil when it cannot tell.
    static func secondsSinceProcessStart(now: Date = Date()) -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return started > 0 ? now.timeIntervalSince1970 - started : nil
    }
}

/// The phone's network for the measurement's two halves (Wi-Fi and cellular).
final class CompanionNetworkKind: @unchecked Sendable {
    static let shared = CompanionNetworkKind()
    private let monitor = NWPathMonitor()
    private let kind = OSAllocatedUnfairLock<String?>(initialState: nil)

    private init() {
        monitor.pathUpdateHandler = { [kind] path in
            let value = path.usesInterfaceType(.wifi) ? "wifi"
                : path.usesInterfaceType(.cellular) ? "cellular" : "other"
            kind.withLock { $0 = path.status == .satisfied ? value : "offline" }
        }
        monitor.start(queue: DispatchQueue(label: "companion.network-kind"))
    }

    static var current: String? {
        shared.kind.withLock { $0 }
    }
}
