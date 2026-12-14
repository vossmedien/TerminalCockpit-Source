import CodexAPI
import CoreDomain
import Foundation
import Observation

/// Retains ID/time metadata from explicitly read lead-chat pages, without navigation history reads.
@MainActor
@Observable
final class CockpitProjectLeadUnreadMessages {
    enum DetailCoverage: Equatable {
        case unknown
        case partial(Int?)
        case lastKnown(Int)
    }

    static let shared = CockpitProjectLeadUnreadMessages()
    private static let readThroughDefaultsKey = "cockpit.project-lead.read-messages.v4.read-through"
    private static let boundaryMessageDefaultsKey = "cockpit.project-lead.read-messages.v4.boundary-messages"

    private struct Message: Hashable {
        let id: String
        let recordedAt: Date
    }

    private var readThroughByLead: [UUID: Date]
    private var boundaryReadMessageIDsByLead: [UUID: Set<String>]
    private var messagesByLead: [UUID: [Message]] = [:]
    private var marksReadWhenLoaded = Set<UUID>()
    private var detailSourceKeys: [UUID: String] = [:]
    private var nextDetailCursors: [UUID: CodexVisibleHistoryCursor] = [:]
    private var partialDetails = Set<UUID>()
    private var missingDetailMetadata = Set<UUID>()

    init(defaults: UserDefaults = .cockpit) {
        let readThrough = defaults.dictionary(forKey: Self.readThroughDefaultsKey) as? [String: Double] ?? [:]
        readThroughByLead = readThrough.reduce(into: [:]) { result, entry in
            guard let bindingID = UUID(uuidString: entry.key) else { return }
            result[bindingID] = Date(timeIntervalSince1970: entry.value)
        }
        let boundary = defaults.dictionary(forKey: Self.boundaryMessageDefaultsKey) as? [String: [String]] ?? [:]
        boundaryReadMessageIDsByLead = boundary.reduce(into: [:]) { result, entry in
            guard let bindingID = UUID(uuidString: entry.key) else { return }
            result[bindingID] = Set(entry.value)
        }
        self.defaults = defaults
    }

    func unreadCount(for binding: ProjectLeadBinding) -> Int {
        guard let readThrough = readThroughByLead[binding.id] else { return 0 }
        let boundaryRead = boundaryReadMessageIDsByLead[binding.id] ?? []
        return messagesByLead[binding.id, default: []].count {
            $0.recordedAt > readThrough || ($0.recordedAt == readThrough && !boundaryRead.contains($0.id))
        }
    }

    /// Opening the chat only requests the mark; the next valid, complete detail page applies it.
    /// Marking from earlier pages could erase newer coverage or hide a reply that arrives meanwhile.
    func markRead(for binding: ProjectLeadBinding) {
        marksReadWhenLoaded.insert(binding.id)
    }

    private func observe(_ messages: [Message], for binding: ProjectLeadBinding) {
        messagesByLead[binding.id] = messages
        let markRequested = marksReadWhenLoaded.remove(binding.id) != nil
        if readThroughByLead[binding.id] == nil || markRequested {
            setReadThrough(for: binding, messages: messages)
            save()
        }
    }

    private static func assistantMessages(from entries: [CodexVisibleHistoryEntry]) -> [Message] {
        var ids = Set<String>()
        return entries.compactMap { entry in
            guard entry.message.role == .assistant, let id = entry.message.id, !id.isEmpty,
                  let recordedAt = entry.recordedAt, ids.insert(id).inserted else { return nil }
            return Message(id: id, recordedAt: recordedAt)
        }
    }

    @ObservationIgnored private var defaults: UserDefaults

    private func save() {
        let readThrough = readThroughByLead.reduce(into: [String: Double]()) { result, entry in
            result[entry.key.uuidString] = entry.value.timeIntervalSince1970
        }
        let boundary = boundaryReadMessageIDsByLead.reduce(into: [String: [String]]()) { result, entry in
            result[entry.key.uuidString] = entry.value.sorted()
        }
        defaults.set(readThrough, forKey: Self.readThroughDefaultsKey)
        defaults.set(boundary, forKey: Self.boundaryMessageDefaultsKey)
    }

    private func setReadThrough(for binding: ProjectLeadBinding, messages: [Message]) {
        let cutoff = messages.map(\.recordedAt).max() ?? .distantPast
        if let previous = readThroughByLead[binding.id], cutoff < previous {
            return
        }
        let boundary = Set(messages.lazy.filter { $0.recordedAt == cutoff }.map(\.id))
        if readThroughByLead[binding.id] == cutoff {
            boundaryReadMessageIDsByLead[binding.id, default: []].formUnion(boundary)
            return
        }
        readThroughByLead[binding.id] = cutoff
        boundaryReadMessageIDsByLead[binding.id] = boundary
    }
}

extension CockpitProjectLeadUnreadMessages {
    func detailCoverage(for binding: ProjectLeadBinding, sourceKey: String) -> DetailCoverage {
        guard detailSourceKeys[binding.id] == sourceKey else { return .unknown }
        if partialDetails.contains(binding.id) {
            return .partial(readThroughByLead[binding.id] == nil ? nil : unreadCount(for: binding))
        }
        // A completed detail read has no native snapshot generation; it is always a last-known count.
        return .lastKnown(unreadCount(for: binding))
    }

    /// Observes pages already fetched by the guarded detail caller; never starts another history read.
    @discardableResult
    func observeDetailPage(
        _ page: CodexVisibleHistoryPage, for binding: ProjectLeadBinding,
        sourceKey: String, cursor: CodexVisibleHistoryCursor?,
    ) -> Bool {
        guard !sourceKey.isEmpty, page.entries.allSatisfy({ $0.message.id?.isEmpty == false }),
              page.nextCursor == nil || (page.nextCursor != cursor && page.nextCursor?.value.isEmpty == false)
        else { return false }
        if cursor == nil {
            detailSourceKeys[binding.id] = sourceKey
            missingDetailMetadata.remove(binding.id)
            messagesByLead[binding.id] = []
        } else {
            guard nextDetailCursors[binding.id] == cursor else { return false }
        }
        guard detailSourceKeys[binding.id] == sourceKey else { return false }
        nextDetailCursors[binding.id] = page.nextCursor
        if page.entries.contains(where: { $0.message.role == .assistant && $0.recordedAt == nil }) {
            missingDetailMetadata.insert(binding.id)
        }
        var ids = Set(messagesByLead[binding.id, default: []].map(\.id))
        messagesByLead[binding.id, default: []].append(contentsOf: Self.assistantMessages(from: page.entries).filter {
            ids.insert($0.id).inserted
        })
        if page.nextCursor != nil || missingDetailMetadata.contains(binding.id) {
            partialDetails.insert(binding.id)
            return true
        }
        partialDetails.remove(binding.id)
        observe(messagesByLead[binding.id, default: []], for: binding)
        return true
    }
}
