import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// A visible message's captured source and recorded origin; neither is inferred from its text.
struct CockpitSessionHistoryItem: Equatable, Identifiable, Sendable {
    struct Binding: Hashable, Codable, Sendable {
        let sessionID: SessionID
        let accountID: AccountID
        let threadID: String
        var historyAccountID: AccountID?
    }

    struct Source: Hashable, Codable, Identifiable, Sendable {
        let sessionID: SessionID
        let accountID: AccountID?
        let threadID: String?
        let project: String
        let session: String
        let provider: String
        var projectID: ProjectID?
        var account: String?
        var historyAccountID: AccountID?
        var id: SessionID {
            sessionID
        }

        var projectKey: String {
            projectID?.rawValue.uuidString ?? "name:" + project
        }

        var binding: Binding? {
            guard let accountID, let threadID,
                  !threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return Binding(
                sessionID: sessionID,
                accountID: accountID,
                threadID: threadID,
                historyAccountID: historyAccountID,
            )
        }

        var referenceKey: String {
            [
                sessionID.rawValue.uuidString,
                accountID?.rawValue.uuidString ?? "",
                threadID ?? "",
                historyAccountID?.rawValue.uuidString ?? "",
            ]
            .joined(separator: "|")
        }
    }

    struct Delivery: Equatable, Sendable {
        enum Phase: String, Sendable {
            case sending, uploaded, received, waitingForInput, delivered, unclear, failed, forwarded
        }

        let phase: Phase
        var detail: String?

        var label: String {
            switch phase {
            case .sending: String(localized: "Wird gesendet …", bundle: .main)
            case .uploaded: String(localized: "In iCloud · wartet auf den Mac", bundle: .main)
            case .received: String(localized: "Am Mac angekommen", bundle: .main)
            case .waitingForInput: String(localized: "Wartet auf freie Eingabe", bundle: .main)
            case .delivered: String(localized: "Zugestellt", bundle: .main)
            case .unclear: String(localized: "Zustellung unklar", bundle: .main)
            case .failed: String(localized: "Nicht zugestellt", bundle: .main)
            case .forwarded: String(localized: "Weitergereicht", bundle: .main)
            }
        }
    }

    enum Origin: Equatable, Sendable {
        case native(role: CodexVisibleMessageRole, retainedID: String)
        case mirroredAssistant(segmentID: String)
        case outgoing(commandID: UUID, delivery: Delivery)
        case report(requestID: UUID)
        case internalNote(eventID: UUID)

        var key: String {
            switch self {
            case let .native(_, id): "native:" + id
            case let .mirroredAssistant(id): "mirror:" + id
            case let .outgoing(id, _): "command:" + id.uuidString
            case let .report(id): "report:" + id.uuidString
            case let .internalNote(id): "note:" + id.uuidString
            }
        }

        var title: String {
            switch self {
            case .native(.user, _): "Du"
            case .native(.assistant, _), .mirroredAssistant: "Agent · Antwort"
            case let .outgoing(_, delivery): "Du · " + delivery.label
            case .report: "KI-Bericht"
            case .internalNote: "Interne Notiz"
            }
        }

        var bubbleKind: String {
            switch self {
            case .native(.user, _), .outgoing: "user"
            case .internalNote: "internal"
            case .report: "report"
            default: "coordinator"
            }
        }
    }

    enum Time: Equatable, Sendable {
        case native(Date)
        case firstObserved(Date)

        var date: Date {
            switch self {
            case let .native(date), let .firstObserved(date): date
            }
        }

        var label: String {
            let value = date.formatted(date: .abbreviated, time: .shortened)
            if case .firstObserved = self {
                return "Gesehen " + value
            }
            return value
        }
    }

    let source: Source
    let origin: Origin
    let time: Time
    let markdown: String
    var id: String {
        source.referenceKey + "|" + origin.key
    }

    static func recent(_ items: [Self]) -> [Self] {
        items.sorted { $0.time.date == $1.time.date ? $0.id < $1.id : $0.time.date > $1.time.date }
            .prefix(100).sorted { $0.time.date == $1.time.date ? $0.id < $1.id : $0.time.date < $1.time.date }
    }
}
