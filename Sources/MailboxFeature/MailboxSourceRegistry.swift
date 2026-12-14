import AutomationDomain
import Foundation

/// Lists only adapters that the composition root actually installed; a path alone never enables a mail program.
public actor MailboxSourceRegistry {
    private var readers: [MailSourceID: any MailboxReading]

    public init(readers: [any MailboxReading]) {
        self.readers = [:]
        for reader in readers {
            self.readers[reader.program.id] = reader
        }
    }

    public func programs() -> [MailProgramDescriptor] {
        readers.values.map(\.program).sorted { left, right in
            if left.id == .appleMail {
                return true
            }
            if right.id == .appleMail {
                return false
            }
            return left.displayName.localizedCaseInsensitiveCompare(right.displayName) == .orderedAscending
        }
    }

    public func discover(sourceID: MailSourceID) async throws -> MailSourceCatalog {
        try await reader(for: sourceID).discover()
    }

    public func search(sourceID: MailSourceID, query: MailQuery) async throws -> [MailMessageSnapshot] {
        try await reader(for: sourceID).search(query)
    }

    public func searchResult(sourceID: MailSourceID, query: MailQuery) async throws -> MailSearchResult {
        try await reader(for: sourceID).searchResult(query)
    }

    public func message(sourceID: MailSourceID, reference: MailMessageReference) async throws -> MailMessageSnapshot {
        guard reference.sourceID == sourceID else { throw MailboxReadError.notFound }
        return try await reader(for: sourceID).message(for: reference)
    }

    private func reader(for sourceID: MailSourceID) throws -> any MailboxReading {
        guard let reader = readers[sourceID] else { throw MailboxReadError.unavailable }
        return reader
    }
}
