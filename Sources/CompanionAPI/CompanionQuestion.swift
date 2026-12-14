import Foundation

/// An open question mirrored from the Mac's question center. Written into the alerts zone, so
/// every new question reaches the iPhone as a visible push.
public struct CompanionQuestion: CompanionItem {
    public static let kind = CompanionItemKind.question
    public static let maximumTextLength = 4000

    /// How an answer travels on the Mac; mirrors the question center's routes.
    public enum Route: String, Codable, Sendable {
        /// Answered through the coordinator.
        case orchestration
        /// Typed into the session's own terminal.
        case terminal
        /// Kept for older records; the Mac no longer sends it: every question is answerable here.
        case macOnly
        /// A worker waiting for approval; answered with approve or decline.
        case delegation
    }

    /// What kind of decision it is, for the iPhone's presentation.
    public enum Kind: String, Codable, Sendable {
        /// A question in words, answered with text or one of the options it lists.
        case question
        /// A selection the CLI shows in its terminal (AskUserQuestion, a permission prompt, an
        /// approval): answered by choosing an option, which the Mac presses in the terminal.
        case dialog
        /// A worker waiting for approval.
        case delegation
        /// A goal paused because the session only waited for the user.
        case goalWait
    }

    /// An option of a terminal selection, chosen by its number.
    public struct Choice: Codable, Equatable, Sendable {
        public let number: Int
        public let label: String
        /// The option's description, where the CLI gave one; optional for older Macs.
        public var detail: String?

        public init(number: Int, label: String, detail: String? = nil) {
            self.number = number
            self.label = label
            self.detail = detail
        }
    }

    /// An option the question lists in its own words; `answer` is what goes back as the reply.
    public struct TextOption: Codable, Equatable, Sendable {
        public let key: String
        public let label: String
        public let answer: String
        /// The native option's description; older payloads omit it.
        public var detail: String?

        public init(key: String, label: String, answer: String, detail: String? = nil) {
            self.key = key
            self.label = label
            self.answer = answer
            self.detail = detail
        }
    }

    /// The Mac's question identifier, echoed back in commands.
    public let questionID: String
    public let sessionID: UUID
    public let project: String
    public let text: String
    public let route: Route
    public let askedAt: Date
    public let isTimeSensitive: Bool
    // Optional so records from older Macs still decode.
    public var kind: Kind?
    /// The terminal's options; choosing one sends `chooseOption`.
    public var choices: [Choice]?
    /// The step a multi-part dialog is on ("Welche Farbe?"), above its options.
    public var choicePrompt: String?
    /// Where that step stands in a declared dialog ("Frage 1/2 · Domain").
    public var stepTitle: String?
    /// The dialog also takes free text ("Type something"), sent as an answer.
    public var allowsFreeText: Bool?
    public var textOptions: [TextOption]?
    /// The Mac's coordinator suggested `textOptions` for a question that listed none: shown as a suggestion.
    public var textOptionsAreSuggestions: Bool?
    /// Credentials, money, production or pushes to main: marked, still answerable by the user.
    public var isSensitive: Bool?
    /// Which dialog page the options belong to; sent back with a choice, checked by the Mac.
    public var pageKey: String?
    /// An answer reached the Mac and waits there for a free input line; the question stays open
    /// until it is typed. No early command result: older iPhones would read that as done.
    public var isDelivering: Bool?
    public var inboxEventID: String?
    public var inboxDispositionRevision: Int?
    public var isAttentionSuppressed: Bool?
    /// A board item that waits for the user, as `owner/repo#123`. Optional, so older Macs and iPhones
    /// ignore it: the route stays `macOnly` and the note only opens the Cockpit.
    public var boardIssue: String?
    /// The board item is in "Bitte prüfen": the iPhone answers it with "Passt" or "Noch kaputt"
    /// (`boardVerdict`), never with an answer typed into a session.
    public var offersBoardVerdict: Bool?
    /// Short inbox number (`Q<n>`) bound to the question's `eventID` on the Mac (TC#226 / TC#236).
    /// Optional so older Macs and older iPhones ignore or omit it cleanly.
    public var shortID: String?
    /// Separates an option's number from its page in `chooseOption`'s text.
    public static let pageSeparator = "\u{1F}"

    public init(
        questionID: String, sessionID: UUID, project: String, text: String, route: Route, askedAt: Date,
        isTimeSensitive: Bool,
    ) {
        self.questionID = questionID
        self.sessionID = sessionID
        self.project = project
        self.text = String(text.prefix(Self.maximumTextLength))
        self.route = route
        self.askedAt = askedAt
        self.isTimeSensitive = isTimeSensitive
    }

    /// Record names must stay short and stable; the Mac's identifier embeds the question text.
    public var itemID: String {
        Self.stableID(for: questionID)
    }

    public var acceptsTextAnswer: Bool {
        guard route == .orchestration || route == .terminal else { return false }
        return kind != .dialog || allowsFreeText == true
    }

    /// The verdict buttons are shown only for a well-formed issue; the Mac checks it again.
    public var acceptsBoardVerdict: Bool {
        offersBoardVerdict == true && boardIssue.map { CompanionBoardVerdict(issue: $0, fits: true).isValid } == true
    }

    /// A board item's question ID is `board:owner/repo#123:<state>`; the state makes the occurrence.
    public static let boardQuestionPrefix = "board:"

    /// The board issue a notification action names, from the question ID alone (the app may run
    /// without its synced state when an action arrives).
    public static func boardIssue(inQuestionID questionID: String) -> String? {
        guard questionID.hasPrefix(boardQuestionPrefix) else { return nil }
        let rest = questionID.dropFirst(boardQuestionPrefix.count)
        guard let colon = rest.lastIndex(of: ":") else { return nil }
        let issue = String(rest[..<colon])
        return CompanionBoardVerdict(issue: issue, fits: true).isValid ? issue : nil
    }

    public var offersChoices: Bool {
        !(choices ?? []).isEmpty
    }

    public var acceptsDecision: Bool {
        route == .delegation
    }

    /// FNV-1a over the UTF-8 bytes: deterministic across launches and devices, unlike `hashValue`.
    public static func stableID(for questionID: String) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in questionID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16)
    }
}

/// One line of the orchestrator conversation, from either side.
public struct CompanionChatMessage: CompanionItem {
    public static let kind = CompanionItemKind.chat
    public static let maximumStored = 200
    /// `informationalProvenance` of a task an external operator relayed, no words the user typed.
    public static let operatorTaskProvenance = "externalOperatorTask"

    public enum Role: String, Codable, Sendable {
        case user
        case coordinator
    }

    public enum Source: String, Codable, Sendable {
        case mac
        case iPhoneText
        case iPhoneVoice
    }

    public let messageID: UUID
    public let role: Role
    public let source: Source
    public let text: String
    public let createdAt: Date
    public let requestID: UUID?
    public let conversationID: UUID?
    public let turnID: UUID?
    /// The tile a message came from or is about, e.g. an "@orchestrator" request typed there: such
    /// a `.user` message is not the user's own chat line. Optional, like `failed`, for older Macs.
    public var origin: String?
    public var originSessionID: UUID?
    /// What the message is about failed: its delivery, the orchestrator's answer, or a request the
    /// Cockpit left open when it quit. The text says which.
    public var failed: Bool?
    /// The actual request this coordinator reply answers; delivery receipts alone are not answers.
    public var inReplyTo: UUID?
    /// Project conversation identity carried from the original command through the host journal.
    public var targetBinding: CompanionSessionBinding?
    public var projectRequest: CompanionProjectChatRequest?
    /// Mac-owned information retains its non-user authority, including unknown future provenance.
    public var informationalProvenance: String?
    /// Original report evidence; only the Mac acknowledges its immutable inbox file.
    public var workerReportFileName: String?
    public var workerReportFileDigest: String?
    public var workerReportAwaitingAcknowledgement: Bool?

    public init(
        messageID: UUID, role: Role, source: Source, text: String, createdAt: Date,
        requestID: UUID? = nil, conversationID: UUID? = nil, turnID: UUID? = nil,
    ) {
        self.messageID = messageID
        self.role = role
        self.source = source
        self.text = text
        self.createdAt = createdAt
        self.requestID = requestID
        self.conversationID = conversationID
        self.turnID = turnID
    }

    public var itemID: String {
        messageID.uuidString
    }

    /// Written or spoken by the user, not relayed from a tile. A tile's request starts with
    /// "@Title: "; the user's own instruction to a chosen session carries that session as its origin
    /// too, but no such prefix, and a message spoken on the iPhone is always the user's.
    public var isOwn: Bool {
        guard role == .user, !isInformational else { return false }
        guard let origin, source != .iPhoneVoice else { return true }
        return !text.hasPrefix("@\(origin): ")
    }

    public var isInformational: Bool {
        informationalProvenance != nil || workerReportFileName != nil || workerReportFileDigest != nil
            || workerReportAwaitingAcknowledgement != nil
    }

    /// The text without the "@Title: " a relayed request starts with; the origin names the tile.
    public var bodyText: String {
        guard let origin, text.hasPrefix("@\(origin): ") else { return text }
        return String(text.dropFirst(origin.count + 3))
    }
}
