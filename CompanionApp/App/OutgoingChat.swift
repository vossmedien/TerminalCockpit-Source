import CompanionAPI
import UIKit

/// The user's local echo and actual received verdict, never an execution queue.
struct OutgoingChat: Identifiable, Equatable, Codable {
    private(set) var id: UUID
    let text: String
    var image: Data?
    var thumbnail: UIImage?
    let createdAt: Date
    var plannedCommandID: UUID
    var plannedAt: Date
    var commandID: UUID?
    var uploadError: String?
    var uploadInFlight: Bool
    var uploadUncertain: Bool
    var verdict: CompanionCommandResult?
    var receivedAt: Date?
    let targetBinding: CompanionSessionBinding?
    let projectRequest: CompanionProjectChatRequest?
    let deviceName: String?
    /// Frozen wire action. Nil belongs to the original global-chat format.
    let chatAction: String?
    /// The request went to an existing lead without a binding: its delivery has no receipt to prove
    /// against, unlike a first start, which stays open until it has one.
    var isLeadMessage: Bool?

    @MainActor init(
        text: String, image: Data?, thumbnail: UIImage?, targetBinding: CompanionSessionBinding? = nil,
        projectRequest: CompanionProjectChatRequest? = nil, isLeadMessage: Bool? = nil,
    ) {
        id = UUID()
        self.text = text
        self.image = image
        self.thumbnail = thumbnail
        self.targetBinding = targetBinding
        self.projectRequest = projectRequest
        self.isLeadMessage = isLeadMessage
        chatAction = targetBinding == nil && projectRequest == nil ? "chat" : "projectChat"
        deviceName = UIDevice.current.name
        createdAt = Date()
        plannedCommandID = UUID()
        plannedAt = createdAt
        uploadInFlight = true
        uploadUncertain = false
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, image, createdAt, plannedCommandID, plannedAt, commandID, uploadError
        case uploadInFlight, uploadUncertain, verdict, receivedAt, targetBinding, projectRequest, deviceName, chatAction
        case isLeadMessage
    }

    @MainActor var command: CompanionCommand {
        var command = CompanionCommand(
            commandID: plannedCommandID, action: chatAction.flatMap(CompanionCommand.Action.init(rawValue:)) ?? .chat,
            sessionID: targetBinding?.sessionID,
            text: text.isEmpty ? nil : text, imageData: image,
            deviceName: deviceName ?? UIDevice.current.name, createdAt: plannedAt,
        )
        command.targetBinding = targetBinding
        command.projectRequest = projectRequest
        command.sourceAccountID = targetBinding?.accountID
        command.sourceThreadID = targetBinding?.threadID
        return command
    }

    var projectID: UUID? {
        targetBinding?.projectID ?? projectRequest?.projectID
    }

    var isProjectChat: Bool {
        targetBinding != nil || projectRequest != nil
    }

    var hasSupportedChatAction: Bool {
        guard targetBinding == nil || projectRequest == nil else { return false }
        return isProjectChat ? chatAction == "projectChat" : chatAction == nil || chatAction == "chat"
    }

    func matches(_ result: CompanionCommandResult) -> Bool {
        let preserves = verdict?.receipt.map { result.receipt?.preservesIdentity(of: $0) == true } ?? true
        guard preserves, result.commandID == plannedCommandID, result.targetBinding == targetBinding,
              result.projectRequest == projectRequest else { return false }
        if let request = projectRequest {
            return result.receipt.map {
                $0.commandID == plannedCommandID && !$0.intentID.isEmpty
                    && $0.projectRequest == request && request.contains($0.binding)
                    && $0.actionSlotID == request.assignmentID.uuidString
                    && [request.assignmentID.uuidString, plannedCommandID.uuidString].contains($0.intentID)
            } ?? true
        }
        return result.receipt.map { $0.commandID == plannedCommandID && $0.binding == targetBinding } ?? true
    }

    func matches(_ message: CompanionChatMessage) -> Bool {
        guard !message.isInformational, message.projectRequest == projectRequest else { return false }
        guard let request = projectRequest else { return message.targetBinding == targetBinding }
        if message.role == .user {
            return message.targetBinding == nil
        }
        guard let receipt = verdict?.receipt, receipt.projectRequest == request else { return false }
        return message.targetBinding == receipt.binding && request.contains(receipt.binding)
    }
}

extension OutgoingChat {
    func preservesEchoContent(of original: Self) -> Bool {
        createdAt == original.createdAt && text == original.text && image == original.image
            && targetBinding == original.targetBinding && projectRequest == original.projectRequest
            && (chatAction == original.chatAction || (chatAction == nil && original.chatAction == "chat"))
    }

    func preservesEchoWire(of original: Self) -> Bool {
        preservesEchoContent(of: original) && plannedCommandID == original.plannedCommandID
            && plannedAt == original.plannedAt
    }

    /// An old phone reused its echo ID for a new request. Preserve both original requests as history only.
    func legacyAttempt() -> Self {
        var attempt = self
        attempt.id = plannedCommandID
        return attempt
    }

    /// Merges old-phone evidence only for the same global request; immutable wire fields remain in v2.
    @MainActor func reconcilingLegacy(_ old: Self) -> Self {
        guard !isProjectChat, hasSupportedChatAction else { return self }
        var merged = self
        if let received = old.receivedAt {
            merged.receivedAt = receivedAt ?? received
        }
        if let received = old.verdict, matches(received),
           verdict == nil || (!CompanionChatRetention.isSettled(self) && CompanionChatRetention.isSettled(old)) {
            merged.verdict = received
        }
        if merged.verdict != nil || merged.receivedAt != nil {
            merged.uploadUncertain = false
            merged.uploadInFlight = false
            merged.uploadError = nil
        }
        if old.commandID == plannedCommandID {
            merged.commandID = old.commandID
        }
        return merged
    }
}

enum ChatDelivery: Equatable {
    case sending
    case sent
    case accepted(String)
    case received
    case answered
    case unclear(String)
    case failed(String)
}

extension CompanionCommandResult.Reason {
    var label: String {
        switch self {
        case .expired: String(localized: "Abgelaufen – bitte erneut senden")
        case .notPermitted: String(localized: "Auf dem Mac nicht freigegeben")
        case .malformed: String(localized: "Unvollständig")
        case .alreadyProcessed: String(localized: "Bereits erledigt")
        case .targetGone: String(localized: "Nicht mehr offen")
        case .failed: String(localized: "Auf dem Mac fehlgeschlagen")
        }
    }
}
