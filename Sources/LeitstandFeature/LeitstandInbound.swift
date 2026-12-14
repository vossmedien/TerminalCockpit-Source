import Foundation

public enum LeitstandVerdict: String, Sendable, Equatable {
    case passt, kaputt
}

public enum LeitstandCommandAction: Sendable, Equatable {
    /// `page`: the dialog page the words were written for. `eventID` (TC#179): the decision the answer is for,
    /// as `cockpit_inbox_decisions` lists it; when sent it goes before `questionID`, and one that does not name
    /// that question's waiting entry is refused.
    case questionAnswer(questionID: String, sessionID: String?, text: String, page: String?, eventID: String? = nil)
    case questionChoose(questionID: String, sessionID: String?, number: Int, page: String?, eventID: String? = nil)
    case questionApprove(questionID: String, sessionID: String?, eventID: String? = nil)
    case questionDecline(questionID: String, sessionID: String?, eventID: String? = nil)
    /// `occurrence`: the state of the issue the user judged (`LeitstandBoardRow.occurrence`, a question row's id).
    case boardVerdict(repository: String, number: Int, verdict: LeitstandVerdict, occurrence: String, text: String?)
    case boardCapture(text: String, repository: String?)
    /// "Starten" of an issue in "Bereit".
    case boardStart(repository: String, number: Int)
    case task(LeitstandTaskCommand)
}

public struct LeitstandCommand: Sendable, Equatable {
    public var id: String
    public var issuedAt: Date?
    public var action: LeitstandCommandAction
}

/// A command that parsed, or one the session must answer with `rejected`.
public enum LeitstandIncomingCommand: Sendable, Equatable {
    case command(LeitstandCommand)
    case rejected(id: String, reason: String)
}

/// Relay -> Mac messages. Unknown `t` and non-JSON yield nil (dropped by the protocol).
public enum LeitstandInbound: Sendable, Equatable {
    case demand(Set<LeitstandArea>)
    case resync(LeitstandArea)
    case command(LeitstandIncomingCommand)
    /// Sealed companion records an iPhone sent over the direct lane (ADR 0064, point 8).
    case companion(String)
    /// How many iPhones listen on the direct lane.
    case lane(phones: Int)

    public static let maximumIDBytes = 100
    /// An inbox event ID (`tile-dialog|question|<session>|<id>`, `question|<occurrence>`) is longer than a UUID.
    public static let maximumEventIDBytes = 512
    /// The relay's own bound for a companion frame.
    public static let maximumCompanionBytes = 720_000

    public static func parse(_ text: String) -> LeitstandInbound? {
        guard let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["t"] as? String
        else { return nil }
        switch type {
        case "demand":
            let names = object["areas"] as? [Any] ?? []
            return .demand(Set(names.compactMap { ($0 as? String).flatMap(LeitstandArea.init(rawValue:)) }))
        case "resync":
            return (object["area"] as? String).flatMap(LeitstandArea.init(rawValue:)).map { .resync($0) }
        case "command":
            // The id is a UUID by protocol; the bound keeps a hostile relay from filling the ledger with text.
            guard let id = object["id"] as? String, !id.isEmpty, id.utf8.count <= maximumIDBytes else { return nil }
            return .command(parseCommand(id: id, object: object))
        case "companion":
            guard let frame = object["data"] as? String, !frame.isEmpty,
                  frame.utf8.count <= maximumCompanionBytes else { return nil }
            return .companion(frame)
        case "lane":
            return (object["phones"] as? Int).flatMap { $0 >= 0 ? .lane(phones: $0) : nil }
        default:
            return nil
        }
    }

    private static func parseCommand(id: String, object: [String: Any]) -> LeitstandIncomingCommand {
        let malformed = LeitstandIncomingCommand.rejected(id: id, reason: "malformed")
        guard let name = object["action"] as? String, let args = object["args"] as? [String: Any],
              let action = parseAction(name, args)
        else { return malformed }
        let issued = (object["issuedAt"] as? String).flatMap(LeitstandWire.parseDate)
        return .command(LeitstandCommand(id: id, issuedAt: issued, action: action))
    }

    private static func text(_ args: [String: Any], _ key: String) -> String? {
        guard let value = args[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// Optional string: absent is fine, a wrong type is malformed (nil result via `Optional<Optional>`).
    private static func optional(_ args: [String: Any], _ key: String) -> String?? {
        guard let raw = args[key] else { return .some(nil) }
        return (raw as? String).map { .some($0) }
    }

    private static func integer(_ args: [String: Any], _ key: String) -> Int? {
        guard let number = args[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        return value.rounded() == value && abs(value) < 1e15 ? Int(value) : nil
    }

    private static func parseAction(_ name: String, _ args: [String: Any]) -> LeitstandCommandAction? {
        switch name {
        case "board.verdict":
            guard let repository = text(args, "repository"), let number = integer(args, "number"),
                  let verdict = (args["verdict"] as? String).flatMap(LeitstandVerdict.init(rawValue:)),
                  let occurrence = text(args, "occurrence"), let note = optional(args, "text") else { return nil }
            return .boardVerdict(
                repository: repository, number: number, verdict: verdict, occurrence: occurrence, text: note,
            )
        case "board.capture":
            guard let body = text(args, "text"), let repository = optional(args, "repository") else { return nil }
            return .boardCapture(text: body, repository: repository)
        case "board.start":
            guard let repository = text(args, "repository"), let number = integer(args, "number") else { return nil }
            return .boardStart(repository: repository, number: number)
        default:
            if let kind = LeitstandTaskCommand.Kind(rawValue: name) {
                return LeitstandTaskCommand.parse(kind, args).map { .task($0) }
            }
            return parseQuestionAction(name, args)
        }
    }

    private static func parseQuestionAction(_ name: String, _ args: [String: Any]) -> LeitstandCommandAction? {
        guard let question = text(args, "questionID"), let session = optional(args, "sessionID"),
              let event = optional(args, "eventID"), event?.isEmpty != true,
              event.map({ $0.utf8.count <= maximumEventIDBytes }) ?? true else { return nil }
        switch name {
        case "question.answer":
            guard let body = args["text"] as? String, let page = optional(args, "page") else { return nil }
            return .questionAnswer(questionID: question, sessionID: session, text: body, page: page, eventID: event)
        case "question.choose":
            guard let number = integer(args, "number"), let page = optional(args, "page") else { return nil }
            return .questionChoose(questionID: question, sessionID: session, number: number, page: page, eventID: event)
        case "question.approve":
            return .questionApprove(questionID: question, sessionID: session, eventID: event)
        case "question.decline":
            return .questionDecline(questionID: question, sessionID: session, eventID: event)
        default:
            return nil
        }
    }
}
