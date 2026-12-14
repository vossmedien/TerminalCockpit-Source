import Foundation

/// Only choices read from the native host's capabilities are selectable. IDs bind that observation.
public struct CompanionModelChoice: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let provider: String
    public let model: String
    public let reasoning: String

    public init(id: String, provider: String, model: String, reasoning: String) {
        self.id = id
        self.provider = provider
        self.model = model
        self.reasoning = reasoning
    }
}

public struct CompanionModelControlSnapshot: Codable, Equatable, Sendable {
    public let capabilityRevision: String
    public let observedAt: Date
    public let choices: [CompanionModelChoice]
    public var activeChoiceID: String?
    /// Managed configuration is not evidence of a native turn's model or reasoning.
    public var configuredChoiceID: String?
    public var requestedChoiceID: String?
    public var nativeTurnModel: CompanionNativeTurnModel?
    public var scheduleID: UUID?
    public var scheduledRun: CompanionScheduleRunSnapshot?
    public var requestID: UUID?
    public var phase: String?
    public var waitReason: String?
    public var applicationPoint: String?

    public init(capabilityRevision: String, observedAt: Date, choices: [CompanionModelChoice]) {
        self.capabilityRevision = capabilityRevision
        self.observedAt = observedAt
        self.choices = choices
    }
}

/// Native confirmation must still check the goal and capability revision at the application point.
public struct CompanionModelChange: Codable, Equatable, Sendable {
    public let capabilityRevision: String
    public let choice: CompanionModelChoice
    public let goalID: String?
    public let goalCreatedAt: Date?

    public init(capabilityRevision: String, choice: CompanionModelChoice, goalID: String?, goalCreatedAt: Date?) {
        self.capabilityRevision = capabilityRevision
        self.choice = choice
        self.goalID = goalID
        self.goalCreatedAt = goalCreatedAt
    }

    public var isValid: Bool {
        !capabilityRevision.isEmpty && !choice.id.isEmpty && !choice.provider.isEmpty
            && !choice.model.isEmpty && !choice.reasoning.isEmpty
            && [capabilityRevision, choice.id, choice.provider, choice.model, choice.reasoning]
            .allSatisfy { $0.utf8.count <= 200 }
    }
}

public struct CompanionRepairRequest: Codable, Equatable, Sendable {
    public let diagnosticID: String
    public let diagnosticObservedAt: Date
    public let capability: String

    public init(diagnosticID: String, diagnosticObservedAt: Date, capability: String) {
        self.diagnosticID = diagnosticID
        self.diagnosticObservedAt = diagnosticObservedAt
        self.capability = capability
    }
}
