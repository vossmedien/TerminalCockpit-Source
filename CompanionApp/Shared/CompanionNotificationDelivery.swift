import CompanionAPI
import CoreFoundation
import CryptoKit
import Foundation
import Synchronization
import UserNotifications

/// Foundation's immutable content snapshot and the NSE callback are shared only here.
/// The callback can be claimed exactly once; mutable content is never shared with expiry.
final class CompanionNotificationDelivery: @unchecked Sendable {
    private let completed = Mutex(false)
    private let callback: (UNNotificationContent) -> Void
    private let fallback: UNNotificationContent

    init(fallback: UNNotificationContent, callback: @escaping (UNNotificationContent) -> Void) {
        self.fallback = (fallback.copy() as? UNNotificationContent) ?? UNMutableNotificationContent()
        self.callback = callback
    }

    var isFinished: Bool {
        completed.withLock { $0 }
    }

    @discardableResult
    func finish(_ content: UNNotificationContent? = nil) -> Bool {
        let won = completed.withLock { finished in
            guard !finished else { return false }
            finished = true
            return true
        }
        guard won else { return false }
        let snapshot = ((content ?? fallback).copy() as? UNNotificationContent) ?? fallback
        callback(snapshot)
        return true
    }
}

enum CompanionNotificationPrivacy {
    /// No UI currently grants this preference. OS banner permission is not a preview opt-in.
    static let previewOptInKey = "companion.notifications.previewOptIn"
    static let occurrenceKey = "companion.notification.occurrence"
    static let groupID = "group.de.exampleorg.TerminalCockpit.Companion"
    private static let announcedKey = "companion.nse.announced.v2"
    private static let legacyAnnouncedKey = "companion.nse.announced"
    static let quietKey = "companion.notification.quiet"

    static var previewsEnabled: Bool {
        guard let defaults = UserDefaults(suiteName: groupID) else { return false }
        return allowsPreviews(in: defaults)
    }

    static func allowsPreviews(in defaults: UserDefaults) -> Bool {
        guard let value = defaults.object(forKey: previewOptInKey) as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    static func occurrenceID(questionID: String, askedAt: Date, pageKey: String? = nil) -> String {
        let base = "\(questionID)|\(askedAt.timeIntervalSince1970)"
        let page = pageKey.map { "|page.\($0.utf8.count):\($0)" } ?? ""
        return digest(base + page)
    }

    static func occurrenceID(_ question: CompanionQuestion) -> String {
        occurrenceID(questionID: question.questionID, askedAt: question.askedAt, pageKey: question.pageKey)
    }

    static func occurrenceID(_ milestone: CompanionMilestone) -> String {
        digest("milestone.\(milestone.milestoneID)|\(milestone.at.timeIntervalSince1970)")
    }

    /// Read-only import when the file ledger is created; no cross-process Defaults mutation.
    static var previousAnnouncements: [String] {
        guard let defaults = UserDefaults(suiteName: groupID) else { return [] }
        let current = defaults.stringArray(forKey: announcedKey) ?? []
        let legacy = defaults.stringArray(forKey: legacyAnnouncedKey) ?? []
        return Array((current + legacy.suffix(200).map(digest)).suffix(200))
    }

    private static func digest(_ identity: String) -> String {
        SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func quietDuplicate(_ content: UNMutableNotificationContent) {
        content.userInfo[quietKey] = true
        content.title = ""
        content.subtitle = ""
        content.body = ""
        content.sound = nil
        content.interruptionLevel = .passive
    }
}

/// Notification-center operations only. No command or mirrored-history state changes.
@MainActor
enum CompanionNotificationReconciliation {
    struct Removal {
        var delivered: [String] = []
        var pending: [String] = []
    }

    /// Verify only known records. Neither old cursors nor nil-token history establish a current set.
    static func readCurrentAlerts(
        _ transport: CompanionTransport, knownRecordNames: Set<String> = [],
        ledger: CompanionNotificationLedger? = .shared,
        finalize: (_ effect: () throws -> Bool) throws -> Bool = { try $0() },
    ) async -> (questions: [CompanionQuestion], milestones: [CompanionMilestone])? {
        guard let reader = transport as? any CompanionAlertSnapshotReading,
              let ledger, let read = try? ledger.beginReadTicket() else { return nil }
        let names = knownRecordNames.union(read.recordNames)
        let changes: CompanionChanges
        do {
            changes = try await reader.currentAlerts(knownRecordNames: names)
        } catch {
            _ = try? finalize {
                try ledger.applySnapshot([:], generation: read.generation, read: read, coveredRecordNames: names)
            }
            return nil
        }
        let returned = changes.items.map(\.recordName) + changes.deletedRecordNames
        guard Set(returned) == names, returned.count == names.count,
              let decoded = decodeAlerts(changes.items) else {
            _ = try? finalize {
                try ledger.applySnapshot([:], generation: read.generation, read: read, coveredRecordNames: names)
            }
            return nil
        }
        let (questions, milestones) = decoded
        guard (try? finalize {
            publishSnapshot(
                questions: questions, milestones: milestones, read: read, ledger: ledger,
                deletedRecordNames: Set(changes.deletedRecordNames), coveredRecordNames: names,
            )
        }) == true, let active = try? ledger.currentOccurrences() else { return nil }
        return (
            questions.filter { active.contains(CompanionNotificationPrivacy.occurrenceID($0)) },
            milestones.filter { active.contains(CompanionNotificationPrivacy.occurrenceID($0)) },
        )
    }

    static func reconcile(
        open: Set<String>, milestones: Set<String>, questions: [CompanionQuestion],
        delivered: [UNNotificationRequest], pending: [UNNotificationRequest],
        wasAnnounced: (String) -> Bool, markAnnounced: (String) -> Void,
        submit: @MainActor (UNNotificationRequest) async throws -> Void, retainedOccurrences: Set<String> = [],
    ) async -> Removal {
        for request in delivered + pending {
            if let privateNotice = privateUnsentReplacement(request) {
                try? await submit(privateNotice)
            }
        }
        let replacement = await replaceGeneric(
            requests: delivered + pending, questions: questions, wasAnnounced: wasAnnounced,
            markAnnounced: markAnnounced, submit: submit,
        )
        let current = Dictionary(questions.map {
            ($0.questionID, CompanionNotificationPrivacy.occurrenceID($0))
        }, uniquingKeysWith: { _, latest in latest })
        var retained: Set<String> = []
        func remove(_ request: UNNotificationRequest) -> Bool {
            guard !replacement.contains(request.identifier) else { return false }
            if preservesReplacement(request.content, current: current, active: retainedOccurrences) {
                return false
            }
            if isStale(
                request.content,
                open: open,
                milestones: milestones,
                current: current,
                replacingGeneric: true,
            ) {
                return true
            }
            guard let identity = occurrence(of: request.content) else { return false }
            return !retained.insert(identity).inserted
        }
        return Removal(
            delivered: delivered.filter(remove).map(\.identifier),
            pending: pending.filter(remove).map(\.identifier),
        )
    }

    private static func replaceGeneric(
        requests: [UNNotificationRequest], questions: [CompanionQuestion],
        wasAnnounced: (String) -> Bool, markAnnounced: (String) -> Void,
        submit: @MainActor (UNNotificationRequest) async throws -> Void,
    ) async -> Set<String> {
        let current = Dictionary(questions.map {
            ($0.questionID, CompanionNotificationPrivacy.occurrenceID($0))
        }, uniquingKeysWith: { _, latest in latest })
        var known = Set(requests.filter {
            !isStale($0.content, open: Set(current.keys), milestones: [], current: current, replacingGeneric: false)
        }.compactMap { occurrence(of: $0.content) })
        var added: Set<String> = []
        for question in questions {
            let identity = CompanionNotificationPrivacy.occurrenceID(question)
            guard !known.contains(identity), !wasAnnounced(identity) else { continue }
            let content = UNMutableNotificationContent()
            CompanionNotificationCategories.apply(question, to: content)
            let request = UNNotificationRequest(
                identifier: questionIdentifier(question), content: content, trigger: nil,
            )
            do {
                try await submit(request)
                known.insert(identity)
                added.insert(request.identifier)
                markAnnounced(identity)
            } catch {
                // The question remains mirrored and the next complete refresh retries the notice only.
                continue
            }
        }
        return added
    }

    nonisolated static func occurrence(of content: UNNotificationContent) -> String? {
        let info = content.userInfo
        if let identity = info[CompanionNotificationPrivacy.occurrenceKey] as? String {
            return identity
        }
        guard let id = info[CompanionNotificationCategories.questionKey] as? String,
              let time = info[CompanionNotificationCategories.askedAtKey] as? Double,
              time.isFinite else { return nil }
        return CompanionNotificationPrivacy.occurrenceID(
            questionID: id, askedAt: Date(timeIntervalSince1970: time),
            pageKey: info[CompanionNotificationCategories.pageKey] as? String,
        )
    }

    nonisolated static func isStale(
        _ content: UNNotificationContent, open: Set<String>, milestones: Set<String>,
        current: [String: String], replacingGeneric: Bool,
    ) -> Bool {
        let info = content.userInfo
        if let id = info[CompanionNotificationCategories.questionKey] as? String {
            guard open.contains(id) else { return true }
            if let expected = current[id], let actual = occurrence(of: content) {
                return actual != expected
            }
            return false
        }
        if let id = info[CompanionNotificationCategories.milestoneKey] as? String {
            return !milestones.contains(id)
        }
        return replacingGeneric && isUnbound(content)
    }

    /// Best-effort silent downgrade of existing unsent notices; preserve route, badge and trigger.
    static func privateUnsentReplacement(
        _ request: UNNotificationRequest, previewsEnabled: Bool = CompanionNotificationPrivacy.previewsEnabled,
    ) -> UNNotificationRequest? {
        let old = request.content
        guard !previewsEnabled, old.userInfo[CompanionNotificationCategories.unsentKey] != nil,
              let content = old.mutableCopy() as? UNMutableNotificationContent else { return nil }
        content.title = String(localized: "Cockpit")
        content.subtitle = ""
        content.body = String(localized: "Eine Nachricht wurde nicht gesendet.")
        content.attachments = []
        guard old.title != content.title || old.subtitle != content.subtitle || old.body != content.body
            || !old.attachments.isEmpty else { return nil }
        content.sound = nil
        content.interruptionLevel = .passive
        return UNNotificationRequest(identifier: request.identifier, content: content, trigger: request.trigger)
    }

    static func unsentContent(
        for id: UUID, title: String, reason: String,
        preferences: UserDefaults? = UserDefaults(suiteName: CompanionNotificationPrivacy.groupID),
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        let previews = preferences.map(CompanionNotificationPrivacy.allowsPreviews(in:)) ?? false
        content.title = previews ? title : String(localized: "Cockpit")
        content.body = previews ? reason : String(localized: "Eine Nachricht wurde nicht gesendet.")
        content.sound = .default
        content.userInfo = [CompanionNotificationCategories.unsentKey: id.uuidString]
        return content
    }
}
