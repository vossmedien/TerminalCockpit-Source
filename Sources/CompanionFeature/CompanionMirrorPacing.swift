import CompanionAPI
import CryptoKit
import Foundation

/// What a record says, apart from what only ages. Sessions and the orchestrator carry leases, read
/// times, quota and file links that differ on every tick although nothing happened; on 31.10.2026
/// that made 12,700 saves an hour (build 1768) until CloudKit refused writes (CKError 6/2009).
struct CompanionMirrorMaterial: Sendable, Equatable {
    let digest: Data
    /// It holds a lease the iPhone needs renewed while it stays valid.
    let isLeased: Bool
    /// It holds file links, which the iPhone opens only within `CompanionFileReference.lifetime`.
    let carriesLinks: Bool
    /// One digest per top-level field: which field moved, for the log, never its content.
    let fields: [String: Data]

    /// `summaryTargets` and `summaryDefaultTarget` are one list the Mac puts into every session, built
    /// from every account's state and model catalog. When it moved (10.11.2026, right after the 30 s
    /// slot that reads usage and loads catalogs for limit switches) all 1,480 session records went into
    /// one pass of 70–205 s. The Mac checks a chosen target again when it runs, so the phone's list may
    /// be one aged pass behind, like the quota.
    private static let volatileKeys: Set<String> = [
        "observedAt", "validUntil", "expiresAt", "generatedAt", "capturedAt", "rereadAt",
        "diagnosticObservedAt", "quota", "tokensToday", "summaryTargets", "summaryDefaultTarget",
    ]

    private init(digest: Data, isLeased: Bool = false, carriesLinks: Bool = false, fields: [String: Data] = [:]) {
        self.digest = digest
        self.isLeased = isLeased
        self.carriesLinks = carriesLinks
        self.fields = fields
    }

    /// The exact payload: every difference counts. For records that only change when something happened.
    init(exact payload: Data) {
        self.init(digest: Self.digest(payload))
    }

    /// The payload without what only ages; a payload that is no JSON counts exactly.
    init(aging payload: Data) {
        var marks = (leased: false, links: false)
        guard let object = try? JSONSerialization.jsonObject(with: payload) else {
            self.init(exact: payload)
            return
        }
        let scrubbed = Self.scrub(object, marks: &marks)
        guard let data = try? JSONSerialization.data(withJSONObject: scrubbed, options: [.sortedKeys]) else {
            self.init(exact: payload)
            return
        }
        self.init(
            digest: Self.digest(data), isLeased: marks.leased, carriesLinks: marks.links,
            fields: Self.fieldDigests(scrubbed),
        )
    }

    /// The top-level fields that differ from `earlier`; a field only one side has counts too.
    func changedFields(since earlier: [String: Data]) -> Set<String> {
        Set(fields.keys).union(earlier.keys).filter { fields[$0] != earlier[$0] }
    }

    private static func fieldDigests(_ object: Any) -> [String: Data] {
        guard let object = object as? [String: Any] else { return [:] }
        return object.reduce(into: [:]) { digests, field in
            let data = try? JSONSerialization.data(withJSONObject: [field.key: field.value], options: [.sortedKeys])
            digests[field.key] = data.map(Self.digest) ?? Data()
        }
    }

    private static func digest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data).prefix(16))
    }

    private static func scrub(_ value: Any, marks: inout (leased: Bool, links: Bool)) -> Any {
        if let list = value as? [Any] {
            return list.map { scrub($0, marks: &marks) }
        }
        guard var object = value as? [String: Any] else { return value }
        if object["validUntil"] != nil {
            marks.leased = true
        }
        object = object.filter { !volatileKeys.contains($0.key) }
        // A file link gets a new ID each time it is issued, and an observation states when it was read.
        if let links = object["fileLinks"] as? [[String: Any]] {
            object["fileLinks"] = links.map { $0.filter { $0.key != "id" } }
            marks.links = marks.links || !links.isEmpty
        }
        if var observation = object["observation"] as? [String: Any] {
            observation["detail"] = nil
            object["observation"] = observation
        }
        // A quota window (TC#131) moves a percent after each turn; only its word counts as a change.
        if object["label"] != nil, let remaining = object["remaining"] as? Double {
            object["remaining"] = remaining <= 0 ? "out" : remaining < 0.2 ? "low" : "free"
        }
        return object.mapValues { scrub($0, marks: &marks) }
    }
}

/// Decides what a pass writes. Three tracks: what the user waits for goes at once, a real change
/// within seconds, a record that only aged when its lease or its display needs it. After CloudKit
/// refused a write the pass ends and the next one waits, instead of halving down to single records
/// and sending them faster than before.
struct CompanionMirrorPacing {
    enum Track: Comparable {
        case prompt, status, aged
    }

    enum Hold {
        case none, promptOnly, all
    }

    static let statusInterval: TimeInterval = 15
    static let agedInterval: TimeInterval = 60
    /// With the reads and the aged pass this stays within `CompanionNativeWorkSnapshot.currentFor` (180 s).
    static let leasedRefresh: TimeInterval = 75
    /// Quota, file links (15 min) and read times. The mean refresh while few records age
    /// (`displayRefresh`), and the longest for a record with file links, so a link stays valid.
    static let agedRefresh: TimeInterval = 10 * 60
    static let agedRecordsPerPass = 40
    /// Status and aged records together, in a pass that also takes about ten seconds at most: one pass
    /// with all of them held chat, sessions and inbox on the iPhone for up to 205 s (10.11.2026). The
    /// rest goes with the next passes, oldest first; what the user waits for goes before them.
    static let recordsPerPass = 120
    static let passBudget: TimeInterval = 10
    /// Removals of records that left the mirror: one CloudKit request a pass.
    static let removalsPerPass = 200
    static let firstPause: TimeInterval = 20
    static let longestPause: TimeInterval = 5 * 60

    /// The time a pass reads to keep to `passBudget`; tests set their own.
    var clock: @Sendable () -> Date = { Date() }

    private(set) var lastStatusPass = Date.distantPast
    private(set) var lastAgedPass = Date.distantPast
    private(set) var retryAfterUntil = Date.distantPast
    private(set) var pauseUntil = Date.distantPast
    private(set) var promptPauseUntil = Date.distantPast
    private(set) var pause: TimeInterval = 0

    /// When a record that only aged is due again (TC#33). At a fixed 10 min, over 400 such records asked
    /// more than the aged pass takes a minute, and the backlog grew while the Mac ran (268 after 4 min,
    /// build 1868); records adopted at a start came due in one minute. So the mean stretches to twice
    /// what the pass takes, and each record keeps its own place in 0.5…1.5 of it: the backlog stays
    /// near one pass.
    static func displayRefresh(of name: String, records: Int, links: Bool = false) -> TimeInterval {
        let rotation = 2 * Double(records) * agedInterval / Double(agedRecordsPerPass)
        // A fixed place in 0..<1 for the name, the same on every pass and after a restart.
        let bytes = SHA256.hash(data: Data(name.utf8)).prefix(2).map { Double($0) }
        let refresh = max(agedRefresh, rotation) * (0.5 + (bytes[0] * 256 + bytes[1]) / 65536)
        return links ? min(refresh, agedRefresh) : refresh
    }

    func hold(now: Date) -> Hold {
        if now < retryAfterUntil || now < promptPauseUntil {
            return .all
        }
        return now < pauseUntil ? .promptOnly : .none
    }

    func statusIsDue(now: Date) -> Bool {
        now.timeIntervalSince(lastStatusPass) >= Self.statusInterval
    }

    func agedIsDue(now: Date) -> Bool {
        now.timeIntervalSince(lastAgedPass) >= Self.agedInterval
    }

    mutating func noteStatusPass(now: Date) {
        lastStatusPass = now
    }

    mutating func noteAgedPass(now: Date) {
        lastAgedPass = now
    }

    /// CloudKit refused: the next full pass waits, doubling up to `longestPause`. What the user waits
    /// for may try again sooner, unless CloudKit named a time; that one holds everything. A refusal
    /// inside a running pause says nothing new and neither doubles nor prolongs it.
    mutating func noteBusy(retryAfter: TimeInterval?, now: Date) {
        if now >= pauseUntil {
            pause = min(max(pause * 2, Self.firstPause), Self.longestPause)
            pauseUntil = now.addingTimeInterval(pause)
        }
        promptPauseUntil = now.addingTimeInterval(Self.firstPause)
        if let retryAfter, retryAfter.isFinite, retryAfter > 0 {
            retryAfterUntil = max(retryAfterUntil, now.addingTimeInterval(retryAfter))
        }
    }

    /// A write inside a pause lets the prompt track go on, but does not end the pause: one heartbeat
    /// that got through says little about the backlog.
    mutating func noteAccepted(now: Date) {
        promptPauseUntil = .distantPast
        guard now >= pauseUntil else { return }
        pause = 0
    }
}

/// One pass's time: a deferrable write starts only while the longest write so far still fits in
/// `passBudget`, so the pass ends near it instead of after it.
struct CompanionMirrorPassBudget {
    let clock: @Sendable () -> Date
    let began: Date
    private(set) var longest: TimeInterval = 0
    var deferred = 0

    init(clock: @escaping @Sendable () -> Date) {
        self.clock = clock
        began = clock()
    }

    func now() -> Date {
        clock()
    }

    func fitsAnother() -> Bool {
        clock().timeIntervalSince(began) + longest <= CompanionMirrorPacing.passBudget
    }

    mutating func note(_ start: Date) {
        longest = max(longest, clock().timeIntervalSince(start))
    }
}

/// The durable half: what each record said when it last reached iCloud, so a restart does not write
/// 1,100 unchanged records again. Only digests and record names, which hold no content.
struct CompanionMirrorLedger {
    private static let key = "companion.mirror.material.v1"
    static let saveInterval: TimeInterval = 5 * 60

    private(set) var material: [String: Data]
    private(set) var savedAt: [String: Date] = [:]
    /// Field digests of what this run saved, for naming which field moved; not stored.
    private(set) var fields: [String: [String: Data]] = [:]
    private var isDirty = false
    private var lastSave = Date.distantPast

    init(defaults: UserDefaults) {
        material = defaults.data(forKey: Self.key)
            .flatMap { try? PropertyListDecoder().decode([String: Data].self, from: $0) } ?? [:]
    }

    mutating func noteSaved(_ name: String, material saved: CompanionMirrorMaterial?, now: Date) {
        material[name] = saved?.digest
        fields[name] = saved.flatMap { $0.fields.isEmpty ? nil : $0.fields }
        savedAt[name] = now
        isDirty = true
    }

    /// Same content as the last run stored: nothing to write, but its age starts now.
    mutating func noteAdopted(_ name: String, now: Date) {
        savedAt[name] = now
    }

    mutating func forget(_ names: some Sequence<String>) {
        for name in names where material.removeValue(forKey: name) != nil {
            isDirty = true
        }
        for name in names {
            savedAt[name] = nil
            fields[name] = nil
        }
    }

    /// What is due for saving, if anything; encoding 1,400 entries does not belong on the main actor.
    mutating func takeDue(now: Date) -> [String: Data]? {
        guard isDirty, now.timeIntervalSince(lastSave) >= Self.saveInterval else { return nil }
        lastSave = now
        isDirty = false
        return material
    }

    /// Quitting: what the last five minutes wrote, or the next start takes an older state for uploaded.
    mutating func flush(to defaults: UserDefaults) {
        guard isDirty, let encoded = try? PropertyListEncoder().encode(material) else { return }
        isDirty = false
        Self.store(encoded, in: defaults)
    }

    static func store(_ encoded: Data, in defaults: UserDefaults) {
        defaults.set(encoded, forKey: key)
    }

    /// The iCloud side is gone or belongs to another pair; nothing may be taken for uploaded.
    mutating func removeAll(from defaults: UserDefaults) {
        material = [:]
        savedAt = [:]
        fields = [:]
        isDirty = false
        defaults.removeObject(forKey: Self.key)
    }
}
