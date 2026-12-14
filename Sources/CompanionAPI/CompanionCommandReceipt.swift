import Foundation

/// Projection of the existing host journal. Admission, native delivery and confirmed effect are distinct.
/// Strings preserve future host phases without making older phones drop the containing result.
public struct CompanionCommandReceipt: Codable, Equatable, Sendable {
    public let commandID: UUID
    public let binding: CompanionSessionBinding
    public let intentID: String
    public var projectRequest: CompanionProjectChatRequest?
    public var phase: String
    public var updatedAt: Date
    public var nativeReceiptID: String?
    public var nativeRequestID: String?
    public var nativeTurnID: String?
    public var acceptedAt: Date?
    public var deliveredAt: Date?
    public var appliedAt: Date?
    public var resultAt: Date?
    /// The journal may prove a phase without retaining that event's original timestamp.
    public var nativeDeliveryObservedAt: Date?
    public var effectObservedAt: Date?
    public var resultObservedAt: Date?
    public var waitReason: String?
    public var nextAction: String?
    public var source: String?
    public var scheduleRunID: String?
    public var actionSlotID: String?

    public init(commandID: UUID, binding: CompanionSessionBinding, intentID: String, phase: String, updatedAt: Date) {
        self.commandID = commandID
        self.binding = binding
        self.intentID = intentID
        self.phase = phase
        self.updatedAt = updatedAt
    }

    /// An unknown/future phase never supplies retry authority or proves that an effect did not happen.
    public var isUnresolved: Bool {
        !["verified", "rejected"].contains(phase)
    }

    public var hasNativeDeliveryEvidence: Bool {
        deliveredAt != nil || nativeDeliveryObservedAt != nil
    }

    /// A newer phase belongs to the same admitted native operation, never a replacement receipt.
    public func preservesIdentity(of original: Self) -> Bool {
        commandID == original.commandID && binding == original.binding && intentID == original.intentID
            && projectRequest == original.projectRequest
            && updatedAt >= original.updatedAt
            && (original.nativeReceiptID == nil || nativeReceiptID == original.nativeReceiptID)
            && (original.nativeRequestID == nil || nativeRequestID == original.nativeRequestID)
            && (original.nativeTurnID == nil || nativeTurnID == original.nativeTurnID)
            && (original.actionSlotID == nil || actionSlotID == original.actionSlotID)
            && (original.scheduleRunID == nil || scheduleRunID == original.scheduleRunID)
    }

    public func matches(_ command: CompanionCommand) -> Bool {
        guard commandID == command.commandID, !intentID.isEmpty, binding.isValid,
              projectRequest == command.projectRequest else { return false }
        if let request = projectRequest {
            return command.action == .projectChat && command.targetBinding == nil && request.contains(binding)
                && actionSlotID == request.assignmentID.uuidString
                && [request.assignmentID.uuidString, command.commandID.uuidString].contains(intentID)
        }
        if let project = command.newSessionProject, command.action == .startSession {
            return command.targetBinding == nil && binding.projectID == project.id && binding.projectPath == project
                .path
                && (command.newSessionAccountID.map { binding.accountID == $0 } ?? true)
                && intentID == command.newSessionRequestID?.uuidString
        }
        return command.targetBinding == binding
    }
}

public extension CompanionCommandResult {
    /// A result with a mismatched receipt must not settle another target's local delivery.
    func matches(_ command: CompanionCommand) -> Bool {
        guard commandID == command.commandID else { return false }
        guard targetBinding == command.targetBinding, projectRequest == command.projectRequest else { return false }
        return receipt.map { $0.matches(command) } ?? true
    }
}
