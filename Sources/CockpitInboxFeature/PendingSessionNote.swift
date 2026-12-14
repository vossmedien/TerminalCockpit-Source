import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// The exact note bytes that remain in the inbox until the app records a terminal outcome.
public struct PendingSessionNote: Equatable, Sendable, Identifiable {
    public let id: String
    public let request: SessionNoteRequest
    public let data: Data
    fileprivate let directory: URL

    init(id: String, request: SessionNoteRequest, data: Data, directory: URL) {
        self.id = id
        self.request = request
        self.data = data
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidFile
        case differentInbox
        case changed
    }
}

public extension DelegationInbox {
    /// Reads valid direct note files without consuming them. A restart can therefore repeat the
    /// normal admission checks and resume a delivery that had not reached a terminal outcome.
    func pendingNotes() -> [PendingSessionNote] {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Filter by name first: validating each of the shared inbox's thousands of entries threw an
        // error per non-note name on every delivery pass (load lab, build 9001).
        return names.filter { $0.hasPrefix("note-") && $0.hasSuffix(".json") }
            .compactMap { name -> PendingSessionNote? in
                guard let url = try? directNoteURL(name), let data = try? Data(contentsOf: url),
                      let request = try? decoder.decode(SessionNoteRequest.self, from: data) else { return nil }
                return PendingSessionNote(id: name, request: request, data: data, directory: directory)
            }.sorted {
                $0.request.createdAt == $1.request.createdAt ? $0.id < $1.id : $0.request.createdAt < $1.request
                    .createdAt
            }
    }

    /// Removes only the original direct file after a refusal, expiry, or completed target route.
    /// A file that is already gone counts as acknowledged: otherwise a delivered note stayed pending
    /// and was typed into its target again on every delivery pass.
    func acknowledgeNote(_ pending: PendingSessionNote) throws {
        guard directory.standardizedFileURL.resolvingSymlinksInPath() == pending.directory else {
            throw PendingSessionNote.Failure.differentInbox
        }
        guard (try? validateNoteName(pending.id)) != nil,
              FileManager.default.fileExists(atPath: directory.appendingPathComponent(pending.id).path)
        else { return }
        try requireUnchangedNote(pending)
        try FileManager.default.removeItem(at: directNoteURL(pending.id))
    }

    func requireUnchangedNote(_ pending: PendingSessionNote) throws {
        guard directory.standardizedFileURL.resolvingSymlinksInPath() == pending.directory else {
            throw PendingSessionNote.Failure.differentInbox
        }
        let url = try directNoteURL(pending.id)
        guard try Data(contentsOf: url) == pending.data else { throw PendingSessionNote.Failure.changed }
    }

    private func directNoteURL(_ name: String) throws -> URL {
        try validateNoteName(name)
        let url = directory.appendingPathComponent(name, isDirectory: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw PendingSessionNote.Failure.invalidFile
        }
        return url
    }

    private func validateNoteName(_ name: String) throws {
        guard name.hasPrefix("note-"), name.hasSuffix(".json"), name.utf8.count <= 255,
              !name.contains("/"), !name.contains("\0") else {
            throw PendingSessionNote.Failure.invalidFile
        }
    }
}
