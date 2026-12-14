import CompanionAPI
import Foundation
import Observation

enum CompanionInboxDisposition: String, Sendable {
    case ignore
    case restore
    case markRead
    case markUnread
    case archive
}

struct CompanionInboxCASRequest: Sendable {
    let eventID: String
    let eventRevision: Int
    let dispositionRevision: Int
    let disposition: CompanionInboxDisposition
}

/// The app owns no second inbox ledger. The Mac injects a CAS-capable command bridge at composition.
@MainActor
@Observable
final class CompanionInboxActions {
    typealias Handler = @MainActor (CompanionInboxCASRequest) async throws -> Void

    static let shared = CompanionInboxActions()
    private var handler: Handler?
    private(set) var message: String?
    private(set) var isIgnoringAll = false
    var isInstalled: Bool {
        handler != nil
    }

    func install(_ handler: @escaping Handler) {
        self.handler = handler
        message = nil
    }

    func submit(_ request: CompanionInboxCASRequest) async -> Bool {
        guard !isIgnoringAll else { return false }
        guard let handler else {
            message = String(localized: "Die Mitteilungsaktion ist auf diesem Gerät noch nicht verfügbar.")
            return false
        }
        do {
            try await handler(request)
            message = nil
            return true
        } catch {
            message = String(error.localizedDescription.prefix(240))
            return false
        }
    }

    /// Snapshot once and reuse the existing per-event CAS bridge. Later arrivals are never included.
    /// Sequential commands can be slow for a large inbox; a future Mac batch contract can replace
    /// this loop, while retaining the same per-event revisions and explicit partial-failure result.
    func ignoreAll(_ events: [CompanionInboxEvent]) async -> Bool {
        await updateAll(events, to: .ignore)
    }

    func updateAll(_ events: [CompanionInboxEvent], to disposition: CompanionInboxDisposition) async -> Bool {
        guard !isIgnoringAll, let handler else { return false }
        let pending = events.filter { event in
            switch disposition {
            case .ignore: event.visibility == "normal"
            case .markRead: event.readAt == nil
            case .archive: event.isSourceResolved && event.visibility != "archived"
            case .restore, .markUnread: false
            }
        }
        guard !pending.isEmpty else { return true }
        isIgnoringAll = true
        message = nil
        defer { isIgnoringAll = false }
        var accepted = 0
        for event in pending {
            do {
                try Task.checkCancellation()
                try await handler(.init(
                    eventID: event.eventID, eventRevision: event.eventRevision,
                    dispositionRevision: event.dispositionRevision, disposition: disposition,
                ))
                accepted += 1
            } catch {
                message = "\(accepted) von \(pending.count) Meldungen bestätigt. "
                    + String(error.localizedDescription.prefix(240))
                return false
            }
        }
        return true
    }
}

extension CompanionSync {
    var inboxActionMessage: String? {
        CompanionInboxActions.shared.message
    }

    var canChangeInboxDisposition: Bool {
        (heartbeat?.accessLevel ?? .off) >= .readOnly && CompanionInboxActions.shared.isInstalled && !isIgnoringAllInbox
    }

    var isIgnoringAllInbox: Bool {
        CompanionInboxActions.shared.isIgnoringAll
    }

    var ignorableInboxCount: Int {
        inbox.values.count { $0.visibility == "normal" }
    }

    func ignoreAllInbox() async -> Bool {
        guard canChangeInboxDisposition else { return false }
        return await CompanionInboxActions.shared.ignoreAll(canonicalInbox)
    }

    func updateInboxBatch(_ events: [CompanionInboxEvent], to disposition: CompanionInboxDisposition) async -> Bool {
        guard canChangeInboxDisposition else { return false }
        return await CompanionInboxActions.shared.updateAll(events, to: disposition)
    }

    func updateInbox(_ event: CompanionInboxEvent, to disposition: CompanionInboxDisposition) async -> Bool {
        await CompanionInboxActions.shared.submit(.init(
            eventID: event.eventID,
            eventRevision: event.eventRevision,
            dispositionRevision: event.dispositionRevision,
            disposition: disposition,
        ))
    }
}
