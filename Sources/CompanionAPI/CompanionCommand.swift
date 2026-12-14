import Foundation

/// What the Mac allows the iPhone to do. Off by default; set in the Mac's settings.
public enum CompanionAccessLevel: String, Codable, CaseIterable, Comparable, Sendable {
    case off
    case readOnly
    case answer
    case steer

    private var rank: Int {
        switch self {
        case .off: 0
        case .readOnly: 1
        case .answer: 2
        case .steer: 3
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// A confirmed action from the iPhone. The Mac executes it once, through its existing paths.
public struct CompanionCommand: CompanionItem {
    public static let kind = CompanionItemKind.command
    public static let lifetime: TimeInterval = 5 * 60
    public static let maximumTextLength = 4000
    /// One JPEG per chat message; with base64 in the JSON payload it stays under CloudKit's 1 MB record limit.
    public static let maximumImageBytes = 600_000
    /// How the Mac notes a stored picture in the chat text; the iPhone hides the note next to its thumbnail.
    public static let imageNotePrefix = "[Bild vom iPhone: "

    public enum Action: String, Codable, CaseIterable, Sendable {
        case answerQuestion
        case approveDelegation
        case declineDelegation
        case chat
        /// Project-scoped task-first session launch; older Macs reject the unknown action.
        case startSession
        /// Separate wire action: older Macs reject it instead of routing a project message globally.
        case projectChat
        case instructSession
        case pauseSession
        case resumeSession
        case instructBoundSession
        case pauseBoundSession
        case resumeBoundSession
        case pauseOrchestration
        case resumeOrchestration
        case setOrchestrationMode
        /// Presses a terminal selection's option; `text` carries its number.
        case chooseOption
        case summarizeSession
        case cancelSessionSummary
        case updateInboxDisposition
        case changeSessionModel
        case repairSession
        case manageSchedule
        case archiveWorkflowTask
        case readSessionFile
        /// Captures a task for the GitHub board (board plan §5.1); older Macs reject the unknown action.
        case captureTask
        /// "Passt" / "Noch kaputt" on a board item in "Bitte prüfen" (board plan §7.3); `text` and the picture are the
        /// note.
        case boardVerdict
    }

    public let commandID: UUID
    public let action: Action
    /// The Mac's question identifier for answers and delegation decisions.
    public let questionID: String?
    public let sessionID: UUID?
    public let text: String?
    /// A picture chosen on the iPhone (chat, lead chat, answers, instructions; see `acceptsImage`).
    /// Optional, so commands from older app versions still decode.
    public let imageData: Data?
    /// Identifies the picture after `withoutImage()`, so a changed picture under the same ID
    /// counts as a different command.
    public private(set) var imageDigest: String?
    /// The dialog page a typed answer was written for; the Mac types it only on that page.
    /// Optional, so older apps and Macs still read the command.
    public var pageKey: String?
    /// Summary commands bind to the source the user actually saw, independently of the target account.
    public var sourceAccountID: UUID?
    public var sourceThreadID: String?
    /// Exact observed project/native target. Its presence never widens the paired access level.
    public var targetBinding: CompanionSessionBinding?
    public var projectRequest: CompanionProjectChatRequest?
    /// Exact Mac-advertised project and provider for an idempotent task-first launch.
    public var newSessionProject: CompanionSessionProject?
    public var newSessionProvider: String?
    /// Optional for compatibility with older phones; when present, the Mac binds the launch to this
    /// exact account after rechecking its currently advertised project/provider inventory.
    public var newSessionAccountID: UUID?
    /// Must equal `commandID`; preserved verbatim on retry.
    public var newSessionRequestID: UUID?
    public var modelChange: CompanionModelChange?
    public var repairRequest: CompanionRepairRequest?
    public var scheduleMutation: CompanionScheduleMutation?
    public var summaryTarget: CompanionSummaryTarget?
    /// Only cancellation uses this; a new generation uses `commandID` as its request ID.
    public var summaryRequestID: UUID?
    /// An exact Mac-published reference, never an arbitrary client path.
    public var fileRequest: CompanionFileReference?
    public var inboxMutation: CompanionInboxMutation?
    public var workflowTaskArchive: CompanionWorkflowTaskArchiveMutation?
    /// `captureTask` only: the project repository (`owner/name`) the user chose; nil means automatic
    /// (the intake repository). The Mac checks it against its allowlist.
    public var captureRepository: String?
    public var boardVerdict: CompanionBoardVerdict?
    public let deviceName: String
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        commandID: UUID = UUID(), action: Action, questionID: String? = nil, sessionID: UUID? = nil,
        text: String? = nil, imageData: Data? = nil, deviceName: String, createdAt: Date = Date(),
    ) {
        self.commandID = commandID
        self.action = action
        self.questionID = questionID
        self.sessionID = sessionID
        self.text = text
        self.imageData = imageData
        imageDigest = imageData.map(Self.digest)
        self.deviceName = deviceName
        self.createdAt = createdAt
        expiresAt = createdAt.addingTimeInterval(Self.lifetime)
    }

    public var itemID: String {
        commandID.uuidString
    }

    public var requiredLevel: CompanionAccessLevel {
        action == .chat && targetBinding != nil ? .steer : action.requiredLevel
    }

    /// The same command without its picture, for records that only need its identity.
    public func withoutImage() -> CompanionCommand {
        var copy = CompanionCommand(
            commandID: commandID, action: action, questionID: questionID, sessionID: sessionID, text: text,
            deviceName: deviceName, createdAt: createdAt,
        )
        copy.imageDigest = imageDigest
        copy.pageKey = pageKey
        copy.sourceAccountID = sourceAccountID
        copy.sourceThreadID = sourceThreadID
        copy.targetBinding = targetBinding
        copy.projectRequest = projectRequest
        copy.newSessionProject = newSessionProject
        copy.newSessionProvider = newSessionProvider
        copy.newSessionAccountID = newSessionAccountID
        copy.newSessionRequestID = newSessionRequestID
        copy.modelChange = modelChange
        copy.repairRequest = repairRequest
        copy.scheduleMutation = scheduleMutation
        copy.summaryTarget = summaryTarget
        copy.summaryRequestID = summaryRequestID
        copy.inboxMutation = inboxMutation
        copy.workflowTaskArchive = workflowTaskArchive
        copy.boardVerdict = boardVerdict
        copy.fileRequest = fileRequest
        copy.captureRepository = captureRepository
        return copy
    }

    /// FNV-1a over the bytes and their count: stable across devices, enough to tell pictures apart.
    static func digest(_ data: Data) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return "\(data.count)-\(String(hash, radix: 16))"
    }
}

/// The Mac's answer to a command, shown on the iPhone next to the action.
public struct CompanionCommandResult: CompanionItem {
    public static let kind = CompanionItemKind.commandResult
    public static let retention: TimeInterval = 24 * 60 * 60
    /// The status of a chat request a restart left open: the Mac's reply and the result's detail.
    public static let chatInterruptedDetail = "Nicht beantwortet: Das Cockpit wurde neu gestartet, bevor der "
        + "Orchestrator antworten konnte. Sende die Nachricht bitte erneut, wenn sie noch gilt."
    /// The same for a request that may have acted already: repeating it could act twice.
    public static let chatEffectUnclearDetail = "Nicht beantwortet: Das Cockpit wurde neu gestartet, während die "
        + "Nachricht lief. Eine Aktion kann schon ausgeführt sein; prüfe den Stand, bevor du sie neu schreibst."

    public enum Outcome: String, Codable, Sendable {
        case executed
        case rejected
    }

    public enum Reason: String, Codable, Sendable {
        case expired
        case notPermitted
        case malformed
        case alreadyProcessed
        case targetGone
        case failed
    }

    public let commandID: UUID
    public let outcome: Outcome
    public let reason: Reason?
    public let handledAt: Date
    /// What exactly went wrong, in the user's words ("Die Session läuft nicht mehr."). Optional,
    /// so older apps and Macs still read the result.
    public var detail: String?
    /// The instruction waits in the session's input queue: not typed yet, and no error. A later
    /// result under the same command ID says whether it went in. Sent with `alreadyProcessed`, so
    /// an iPhone without this field shows the unclear delivery it is and offers no retry.
    public var waitsForFreeInput: Bool?
    public var receipt: CompanionCommandReceipt?
    public var targetBinding: CompanionSessionBinding?
    public var projectRequest: CompanionProjectChatRequest?

    /// Transient transport payload; the Mac ledger and iPhone cache store only the receipt.
    public var fileReply: CompanionFileReply?

    public init(
        commandID: UUID, outcome: Outcome, reason: Reason?, handledAt: Date, detail: String? = nil,
        waitsForFreeInput: Bool? = nil, receipt: CompanionCommandReceipt? = nil,
        targetBinding: CompanionSessionBinding? = nil, projectRequest: CompanionProjectChatRequest? = nil,
    ) {
        self.commandID = commandID
        self.outcome = outcome
        self.reason = reason
        self.handledAt = handledAt
        self.detail = detail.map { String($0.prefix(400)) }
        self.waitsForFreeInput = waitsForFreeInput
        self.receipt = receipt
        self.targetBinding = targetBinding
        self.projectRequest = projectRequest
    }

    public var itemID: String {
        commandID.uuidString
    }
}
