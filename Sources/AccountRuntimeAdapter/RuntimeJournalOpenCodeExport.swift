import CryptoKit
import Foundation
import SessionFeature

public enum RuntimeJournalOpenCodeExport {
    /// Native v1 info/parts and v2 type/text exports. The requested session is already bound by
    /// the native export invocation; an explicit different identity in its output is rejected.
    public static func observation(_ data: Data, segment: RuntimeSessionSegment) throws -> RuntimeJournalObservation {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = root["messages"] as? [[String: Any]] else { throw RuntimeJournalError.invalidLog }
        if let id = (root["info"] as? [String: Any])?["id"] as? String, id != segment.threadID {
            throw RuntimeJournalError.bindingChanged
        }
        let entries = try messages.compactMap { message -> RuntimeJournalEntry? in
            let info = message["info"] as? [String: Any]
            let role = (info?["role"] ?? message["type"]) as? String
            guard role == "user" || role == "assistant" else { return nil }
            guard let id = (info?["id"] ?? message["id"]) as? String, !id.isEmpty else {
                throw RuntimeJournalError.missingNativeIdentity
            }
            let parts = message["parts"] as? [[String: Any]] ?? []
            let text = message["text"] as? String ?? parts.compactMap { part in
                part["type"] as? String == "text" ? part["text"] as? String : nil
            }.joined(separator: "\n")
            guard !text.isEmpty else { return nil }
            return .init(nativeID: id, kind: role == "user" ? .user : .assistant, text: text)
        }
        let revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return .init(segment: segment, entries: entries, cursor: .init(revision: revision, complete: true))
    }
}
