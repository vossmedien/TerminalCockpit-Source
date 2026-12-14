import Foundation

public extension CompanionCommand.Action {
    /// Presentation/consumer semantics only. The original wire opcode and authentication stay unchanged.
    var sessionAction: Self {
        switch self {
        case .instructBoundSession: .instructSession
        case .pauseBoundSession: .pauseSession
        case .resumeBoundSession: .resumeSession
        default: self
        }
    }

    var bindingAction: Self? {
        switch self {
        case .instructSession, .instructBoundSession: .instructBoundSession
        case .pauseSession, .pauseBoundSession: .pauseBoundSession
        case .resumeSession, .resumeBoundSession: .resumeBoundSession
        default: nil
        }
    }

    /// A rollback reader sees only this frozen vocabulary; new opcodes never enter its Defaults key.
    var usesLegacyWireFormat: Bool {
        [
            .answerQuestion,
            .approveDelegation,
            .declineDelegation,
            .chat,
            .instructSession,
            .pauseSession,
            .resumeSession,
            .pauseOrchestration,
            .resumeOrchestration,
            .setOrchestrationMode,
            .chooseOption,
            .summarizeSession,
            .cancelSessionSummary,
            .updateInboxDisposition,
        ].contains(self)
    }

    var requiredLevel: CompanionAccessLevel {
        switch self {
        case .updateInboxDisposition, .readSessionFile: .readOnly
        case .answerQuestion, .chat, .chooseOption, .summarizeSession, .cancelSessionSummary: .answer
        default: .steer
        }
    }

    /// Actions that may carry one picture from the iPhone. The Mac stores it as a file and hands its
    /// path on with the words, so any provider can open it (ADR 0025).
    var acceptsImage: Bool {
        [.chat, .projectChat, .answerQuestion, .instructSession, .instructBoundSession, .boardVerdict].contains(self)
    }

    var requiresBinding: Bool {
        [
            .projectChat,
            .instructBoundSession,
            .pauseBoundSession,
            .resumeBoundSession,
            .changeSessionModel,
            .repairSession,
            .manageSchedule,
            .archiveWorkflowTask,
        ].contains(self)
    }
}

extension CompanionCommand.Action {
    var needsText: Bool {
        [
            .answerQuestion, .chat, .projectChat, .startSession, .instructSession, .setOrchestrationMode, .chooseOption,
            .captureTask,
        ].contains(sessionAction)
    }

    var needsQuestion: Bool {
        [.answerQuestion, .approveDelegation, .declineDelegation, .chooseOption].contains(self)
    }

    var needsSession: Bool {
        [.instructSession, .pauseSession, .resumeSession, .summarizeSession, .cancelSessionSummary]
            .contains(sessionAction)
    }
}

public extension CompanionCommand {
    /// Only a persistence view for the frozen legacy decoder. Never upload this projection.
    var legacyStorageView: Self {
        var copy = self
        copy.targetBinding = nil
        copy.projectRequest = nil
        copy.newSessionProject = nil
        copy.newSessionProvider = nil
        copy.newSessionAccountID = nil
        copy.newSessionRequestID = nil
        copy.modelChange = nil
        copy.repairRequest = nil
        copy.scheduleMutation = nil
        copy.workflowTaskArchive = nil
        copy.boardVerdict = nil
        copy.fileRequest = nil
        copy.captureRepository = nil
        return copy
    }

    var isLegacyStorageCompatible: Bool {
        action.usesLegacyWireFormat && self == legacyStorageView
    }
}
