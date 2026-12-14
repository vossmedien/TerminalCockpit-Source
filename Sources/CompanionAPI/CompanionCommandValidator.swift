import Foundation

/// Pure checks every command passes before the Mac looks at its own state.
public enum CompanionCommandValidator {
    public static func rejection(
        for command: CompanionCommand, level: CompanionAccessLevel, alreadyProcessed: Bool, now: Date = Date(),
    ) -> CompanionCommandResult.Reason? {
        if alreadyProcessed {
            return .alreadyProcessed
        }
        if now > command.expiresAt || command.createdAt > now.addingTimeInterval(60) {
            return .expired
        }
        if level < command.requiredLevel {
            return .notPermitted
        }
        if let rejected = fileRejection(for: command, now: now) ?? captureRejection(for: command) {
            return rejected
        }
        if let rejected = newSessionRejection(for: command) ?? bindingRejection(for: command, now: now) {
            return rejected
        }
        let text = command.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let image = command.imageData,
           !command.action.acceptsImage
           || image.isEmpty || image.count > CompanionCommand.maximumImageBytes {
            return .malformed
        }
        // A picture alone is a complete message, answer or instruction.
        let hasContent = !text.isEmpty || (command.action.acceptsImage && command.imageData != nil)
        // Session tasks retain their whole original; the authenticated envelope enforces its byte budget.
        if command.action.needsText,
           !hasContent || (command.action != .startSession && text.count > CompanionCommand.maximumTextLength) {
            return .malformed
        }
        if command.action.needsQuestion, command.questionID?.isEmpty != false {
            return .malformed
        }
        if command.action.needsSession, command.sessionID == nil {
            return .malformed
        }
        if command.action == .setOrchestrationMode, CompanionOrchestrationMode(rawValue: text) == nil {
            return .malformed
        }
        return boardVerdictRejection(for: command) ?? operationRejection(for: command)
            ?? inboxRejection(for: command, now: now)
            ?? summaryRejection(for: command)
    }

    /// A verdict names its board issue; "Noch kaputt" needs words or a picture, "Passt" carries neither.
    private static func boardVerdictRejection(for command: CompanionCommand) -> CompanionCommandResult.Reason? {
        guard command.action == .boardVerdict else { return command.boardVerdict == nil ? nil : .malformed }
        guard let verdict = command.boardVerdict, verdict.isValid, command.questionID == nil,
              command.sessionID == nil, command.targetBinding == nil, command.pageKey == nil,
              command.sourceAccountID == nil, command.sourceThreadID == nil else { return .malformed }
        let words = command.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if verdict.fits {
            return words.isEmpty && command.imageData == nil ? nil : .malformed
        }
        guard !words.isEmpty || command.imageData != nil, words.count <= CompanionCommand.maximumTextLength
        else { return .malformed }
        return nil
    }

    private static func newSessionRejection(for command: CompanionCommand) -> CompanionCommandResult.Reason? {
        guard command.action == .startSession else {
            return command.newSessionProject == nil && command.newSessionProvider == nil
                && command.newSessionAccountID == nil
                && command.newSessionRequestID == nil ? nil : .malformed
        }
        let provider = command.newSessionProvider?.lowercased()
        guard command.newSessionProject?.isValid == true,
              ["codex", "claude", "deepseek"].contains(provider ?? ""),
              command.newSessionRequestID == command.commandID,
              command.targetBinding == nil, command.projectRequest == nil,
              command.questionID == nil, command.sessionID == nil, command.imageData == nil,
              command.pageKey == nil, command.sourceAccountID == nil, command.sourceThreadID == nil,
              command.modelChange == nil, command.repairRequest == nil, command.scheduleMutation == nil,
              command.summaryTarget == nil, command.summaryRequestID == nil, command.inboxMutation == nil,
              command.workflowTaskArchive == nil
        else { return .malformed }
        return nil
    }

    /// A captured task carries only its words and an optional `owner/name`; the Mac decides the rest.
    private static func captureRejection(for command: CompanionCommand) -> CompanionCommandResult.Reason? {
        guard command.action == .captureTask else { return command.captureRepository == nil ? nil : .malformed }
        guard command.questionID == nil, command.sessionID == nil, command.imageData == nil, command.pageKey == nil,
              command.sourceAccountID == nil, command.sourceThreadID == nil, command.targetBinding == nil,
              command.projectRequest == nil, command.newSessionProject == nil, command.newSessionProvider == nil,
              command.newSessionAccountID == nil, command.newSessionRequestID == nil, command.modelChange == nil,
              command.repairRequest == nil, command.scheduleMutation == nil, command.summaryTarget == nil,
              command.summaryRequestID == nil, command.inboxMutation == nil, command.workflowTaskArchive == nil,
              command.fileRequest == nil
        else { return .malformed }
        if let repository = command.captureRepository {
            let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
            let allowed =
                CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
            guard parts.count == 2, parts.allSatisfy({
                !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
            }) else { return .malformed }
        }
        return nil
    }

    private static func fileRejection(for command: CompanionCommand, now: Date) -> CompanionCommandResult.Reason? {
        guard command.action == .readSessionFile else { return command.fileRequest == nil ? nil : .malformed }
        guard let file = command.fileRequest, file.isCurrent(now: now),
              command.sessionID == file.source.sessionID, command.sourceAccountID == file.source.accountID,
              command.sourceThreadID == file.source.threadID, command.targetBinding == nil,
              command.text == nil, command.imageData == nil, command.questionID == nil, command.pageKey == nil,
              command.summaryTarget == nil, command.summaryRequestID == nil, command.projectRequest == nil,
              command.inboxMutation == nil else { return .malformed }
        return nil
    }

    private static func bindingRejection(for command: CompanionCommand, now: Date) -> CompanionCommandResult.Reason? {
        if let request = command.projectRequest {
            guard command.action == .projectChat, request.isCurrent(now: now), command.targetBinding == nil,
                  command.sessionID == nil, command.sourceAccountID == nil, command.sourceThreadID == nil,
                  command.questionID == nil, command.pageKey == nil, command.summaryTarget == nil,
                  command.summaryRequestID == nil, command.inboxMutation == nil else { return .targetGone }
            return nil
        }
        guard let binding = command.targetBinding else { return command.action.requiresBinding ? .targetGone : nil }
        if command.action == .projectChat, binding.leadBindingID == nil {
            return .targetGone
        }
        guard binding.isCurrent(now: now), command.sessionID == binding.sessionID,
              command.sourceAccountID == binding.accountID, command.sourceThreadID == binding.threadID,
              command.action.requiresBinding
        else { return .targetGone }
        return nil
    }

    private static func operationRejection(for command: CompanionCommand) -> CompanionCommandResult.Reason? {
        guard (command.action == .changeSessionModel) == (command.modelChange != nil),
              (command.action == .repairSession) == (command.repairRequest != nil),
              (command.action == .manageSchedule) == (command.scheduleMutation != nil),
              (command.action == .archiveWorkflowTask) == (command.workflowTaskArchive != nil)
        else { return .malformed }
        guard [.changeSessionModel, .repairSession, .manageSchedule, .archiveWorkflowTask].contains(command.action)
        else { return nil }
        guard command.text == nil, command.questionID == nil, command.imageData == nil,
              command.summaryTarget == nil, command.summaryRequestID == nil, command.inboxMutation == nil
        else { return .malformed }
        if let model = command.modelChange, !model.isValid {
            return .malformed
        }
        if let schedule = command.scheduleMutation, !schedule.isValid {
            return .malformed
        }
        if let archive = command.workflowTaskArchive, !archive.isValid {
            return .malformed
        }
        if let repair = command.repairRequest,
           repair.diagnosticID.isEmpty || repair.capability.isEmpty
           || !repair.diagnosticObservedAt.timeIntervalSince1970.isFinite {
            return .malformed
        }
        return nil
    }

    private static func inboxRejection(
        for command: CompanionCommand, now: Date,
    ) -> CompanionCommandResult.Reason? {
        if command.action == .updateInboxDisposition {
            guard command.inboxMutation?.isValid(now: now) == true, command.text == nil,
                  command.questionID == nil, command.sessionID == nil, command.imageData == nil else {
                return .malformed
            }
        } else if command.inboxMutation != nil {
            return .malformed
        }
        return nil
    }

    private static func summaryRejection(for command: CompanionCommand) -> CompanionCommandResult.Reason? {
        if command.action == .summarizeSession,
           command.sourceAccountID == nil
           || command.sourceThreadID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
           || command.summaryTarget?.isValid != true {
            return .malformed
        }
        if command.action == .cancelSessionSummary, command.summaryRequestID == nil {
            return .malformed
        }
        return nil
    }
}
