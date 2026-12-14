import Foundation
import VoiceConversationAPI

/// Text-only local recovery. Each conversation is bounded; unfinished requests are never replayed.
@MainActor
public final class VoiceConversationHistory {
    public typealias Record = VoiceConversationRecord

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "voice.conversation.history.v1") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> Record {
        storedRecord() ?? Record()
    }

    private func storedRecord() -> Record? {
        guard let data = defaults.data(forKey: key), data.count < 1_000_000,
              let record = try? JSONDecoder().decode(Record.self, from: data)
        else { return nil }
        return record
    }

    public func save(_ record: Record, replacingConversation: Bool = false) {
        let existing = storedRecord()
        // An older sheet may finish backend work after a new sheet has already continued.
        // Keep both sets of turns; only acquiring the active conversation may replace its ID.
        guard replacingConversation || existing == nil || existing?.conversationID == record.conversationID
        else { return }
        let merged = existing.map { record.mergingLocal($0) } ?? record.bounded
        if let data = try? JSONEncoder().encode(merged) {
            defaults.set(data, forKey: key)
        }
    }
}
