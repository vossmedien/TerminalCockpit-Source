import CockpitInboxFeature
import CoreDomain
import Foundation
import MacIntegration
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// Executes explicitly requested MCP project registrations through the same guarded controller
    /// path as a direct user chat. The helper only owns durable admission and status reads.
    /// Returns whether unfinished work of its kind remains or could not be judged (`CockpitControlSlots`).
    @discardableResult
    func runDirectProjectCreateCycle() async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitRunningSessionMemory.isTerminating, let orchestration else { return true }
        let store = DirectProjectCreateInbox(inbox: .standard)
        let receipts = await Task.detached(priority: .utility) { try? store.receipts() }.value ?? []
        for receipt in receipts where receipt.phase == .queued {
            await executeDirectProjectCreate(receipt, controller: orchestration, store: store)
        }
        return receipts.contains { [.queued, .creating].contains($0.phase) }
    }

    private func executeDirectProjectCreate(
        _ receipt: DirectProjectCreateReceipt, controller: OrchestrationController,
        store: DirectProjectCreateInbox,
    ) async {
        let creating = await Task.detached(priority: .utility) {
            try? store.transition(receipt, to: .creating)
        }.value
        guard let creating else { return }
        guard let authority = await directProjectCreateAuthority(creating.request, controller: controller) else {
            let error = creating.request.caller.isManaged ? "USER_REQUEST_UNAVAILABLE" : "EXTERNAL_CONTROL_OFF"
            await finishDirectProjectCreate(creating, phase: .failed, error: error, store: store)
            return
        }
        // Before and after (TC#168): only a project this request registered counts as new for the board list.
        await CockpitBoardProjectListing.take(projectController)
        let action = OrchestratorAction(
            kind: .createProject, path: creating.request.path, registerExisting: creating.request.registerExisting,
        )
        let result = await performOrchestratorActions(
            [action], origin: nil, userDirected: true, request: authority,
        )
        guard !result.failed,
              let project = projectController.listedProjects.first(where: {
                  $0.canonicalPath == Self.canonicalProjectPath(for: creating.request.path)
              }) else {
            await finishDirectProjectCreate(
                creating, phase: .failed, error: result.text, store: store,
            )
            return
        }
        await CockpitBoardProjectListing.take(projectController)
        let lead = await startDirectProjectLead(creating.request, projectID: project.id, name: project.name)
        await finishDirectProjectCreate(
            creating, phase: .created, projectID: project.id.rawValue.uuidString,
            canonicalPath: project.canonicalPath, lead: lead, store: store,
        )
    }

    /// The request text the routing check reads, or nil when the request lacks its authority:
    /// a managed tile proves the direct user turn; an external agent acts on the user's setting,
    /// read again here because the user may have switched it off since admission.
    private func directProjectCreateAuthority(
        _ request: DirectProjectCreateRequest, controller: OrchestrationController,
    ) async -> String? {
        guard request.caller.isManaged else {
            // The explicitly named path is the request the routing check reads.
            return request.caller.externalAgentID != nil && ExternalAgentControlSetting.isOn ? request.path : nil
        }
        guard let userRequest = controller.chatMessages.first(where: {
            $0.id.uuidString.lowercased() == request.userRequestID && $0.role == .user
                && $0.provenance == nil && $0.sessionOrigin == nil
        }), await directProjectCreateMatches(request, userRequest: userRequest, chat: controller.chatMessages)
        else { return nil }
        return userRequest.text
    }

    /// Starts the new project's lead with `leadTask` through the existing lead start; nil without one.
    private func startDirectProjectLead(
        _ request: DirectProjectCreateRequest, projectID: ProjectID, name: String,
    ) async -> String? {
        guard let task = request.leadTask, let requestID = UUID(uuidString: request.id) else { return nil }
        return await Self.directProjectLeadStatus(sendAutomaticProjectLeadRequest(
            Self.directProjectLeadBrief(request, task: task, project: name),
            projectID: projectID, requestID: requestID,
        ))
    }

    /// The lead's first assignment names who asked; it is never presented as the user's own words.
    static func directProjectLeadBrief(_ request: DirectProjectCreateRequest, task: String, project: String) -> String {
        let origin = request.caller.externalAgentID.map {
            "Auftrag des externen Agenten \($0) (erklärte Identität, Thread \(request.caller.threadID)) "
                + "mit der Nutzereinstellung „Externe Agenten dürfen Sessions steuern“"
        } ?? "Auftrag der Cockpit-Session \(request.caller.sessionID) nach direktem Nutzerauftrag"
        return "\(origin) für ausschließlich das neu angelegte Projekt \(project). Koordiniere die Arbeit "
            + "über eigene Worker-Sessions mit nativen Goals und prüfe ihre Rückgaben. Bearbeite Projektdateien "
            + "nicht selbst.\n\nProjektauftrag:\n\(task)"
    }

    static func directProjectLeadStatus(_ outcome: UserInstructionOutcome) -> String {
        switch outcome {
        case .delivered: "LEAD_DELIVERED"
        case let .waitingForFreeInput(receipt): "LEAD_WAITING_FOR_INPUT: \(receipt.uuidString.lowercased())"
        case let .awaitingAcceptance(receipt): "LEAD_AWAITING_ACCEPTANCE: \(receipt.uuidString.lowercased())"
        case let .deliveryUnclear(receipt, _): "LEAD_DELIVERY_UNCLEAR: \(receipt.uuidString.lowercased())"
        case let .failed(detail): "LEAD_FAILED: \(detail)"
        }
    }

    private func finishDirectProjectCreate(
        _ receipt: DirectProjectCreateReceipt, phase: DirectProjectCreatePhase, projectID: String? = nil,
        canonicalPath: String? = nil, error: String? = nil, lead: String? = nil, store: DirectProjectCreateInbox,
    ) async {
        let saved = await Task.detached(priority: .utility) {
            try? store.transition(
                receipt, to: phase, projectID: projectID, canonicalPath: canonicalPath, error: error, lead: lead,
            )
        }.value
        if saved == nil {
            CockpitOrchestrationLog.logger.error("direct project-create receipt update failed")
        }
    }

    private static func canonicalProjectPath(for relativePath: String) -> String {
        URL(fileURLWithPath: CanonicalProjectDirectoryCreator.canonicalRootPath, isDirectory: true)
            .appending(path: relativePath).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func directProjectCreateMatches(
        _ request: DirectProjectCreateRequest, userRequest: OrchestrationChatMessage,
        chat: [OrchestrationChatMessage],
    ) async -> Bool {
        guard let source = workspaceSessions.first(where: {
            $0.id.rawValue.uuidString.lowercased() == request.caller.sessionID
                && $0.threadID == request.caller.threadID
                && $0.accountID.rawValue.uuidString.lowercased() == request.caller.accountID
                && $0.path == request.caller.cwd
        }), runtimeStore.runtime(for: source.id)?.lifecycle.isRunning == true else { return false }
        if Self.confirmsDirectProjectCreate(path: request.path, userRequest: userRequest, chat: chat) {
            return true
        }
        guard request.registerExisting,
              await Self.isExistingCanonicalProjectPath(request.path) else { return false }
        return Self.directlyRequestsProjectRegistration(path: request.path, userRequest: userRequest)
    }

    static func confirmsDirectProjectCreate(
        path: String, userRequest: OrchestrationChatMessage, chat: [OrchestrationChatMessage],
    ) -> Bool {
        guard OrchestratorRouting.affirms(userRequest.text),
              let index = chat.firstIndex(where: { $0.id == userRequest.id }), index > chat.startIndex
        else { return false }
        let prior = chat[chat.index(before: index)]
        guard prior.role == .coordinator, prior.provenance == nil, prior.isCockpitEvent == false,
              prior.text.contains("?"),
              prior.text.range(of: path, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        else { return false }
        return true
    }

    /// A direct user turn may replace the coordinator's path question only for a folder that is
    /// already present below the canonical project root. The caller binding is checked separately.
    static func directlyRequestsProjectRegistration(
        path: String, userRequest: OrchestrationChatMessage,
    ) -> Bool {
        guard userRequest.role == .user, userRequest.provenance == nil, userRequest.sessionOrigin == nil,
              directlyNamesProject(path: path, in: userRequest.text),
              let request = requestFragmentNamingProject(path: path, in: userRequest.text),
              explicitlyRequestsRegistration(request), !containsNegation(userRequest.text)
        else { return false }
        return true
    }

    static func isExistingCanonicalProjectPath(
        _ path: String,
        rootURL: URL = URL(fileURLWithPath: CanonicalProjectDirectoryCreator.canonicalRootPath, isDirectory: true),
    ) async -> Bool {
        await Task.detached(priority: .utility) {
            CanonicalProjectDirectoryCreator.isExistingCanonicalProjectPath(path, rootURL: rootURL)
        }.value
    }

    private static func directlyNamesProject(path: String, in text: String) -> Bool {
        let canonicalPath = canonicalProjectPath(for: path)
        return containsExactPath(path, in: text) || containsExactPath(canonicalPath, in: text)
    }

    private static func containsExactPath(_ path: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        while let range = text.range(of: path, options: options, range: searchStart ..< text.endIndex) {
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            if !isPathCharacter(before), isUnambiguousPathEnd(after: range.upperBound, in: text) {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isPathCharacter(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.isLetter || character.isNumber || "/._-+".contains(character)
    }

    private static func isUnambiguousPathEnd(after index: String.Index, in text: String) -> Bool {
        guard index < text.endIndex else { return true }
        if text[index] == "." {
            let next = text.index(after: index)
            return next == text.endIndex || !(text[next].isLetter || text[next].isNumber)
        }
        guard text[index].isWhitespace else { return !isPathCharacter(text[index]) }
        let remainder = text[index...].drop(while: \.isWhitespace)
        guard let first = remainder.first, first.isLetter else { return true }
        let word = String(remainder.prefix(while: \.isLetter)).folding(
            options: [.caseInsensitive, .diacriticInsensitive], locale: nil,
        )
        let allowedFollowers: Set = [
            "als", "as", "bitte", "direkt", "im", "in", "jetzt", "sofort", "unter", "zu", "zum", "zur",
            "anlegen", "anlege", "anlegt", "erstellen", "erstelle", "registrieren", "registriere", "register",
        ]
        return allowedFollowers.contains(word)
    }

    private static func requestFragmentNamingProject(path: String, in text: String) -> String? {
        let canonicalPath = canonicalProjectPath(for: path)
        return text.split(whereSeparator: { "!?;\n".contains($0) }).map(String.init).first {
            containsExactPath(path, in: $0) || containsExactPath(canonicalPath, in: $0)
        }
    }

    private static func explicitlyRequestsRegistration(_ text: String) -> Bool {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let words = folded.lowercased().split { !$0.isLetter }.map(String.init)
        let intent: Set = [
            "anlegen", "anlege", "anlegt", "registrieren", "registriere", "hinzufugen", "hinzufuge", "register", "add",
        ]
        return words.contains(where: intent.contains) && !containsNegation(text)
    }

    private static func containsNegation(_ text: String) -> Bool {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        let negation: Set = [
            "nein", "nicht", "kein", "keine", "keinen", "ohne", "stop", "stopp", "not", "never", "dont",
            "wie", "warum", "why", "how",
        ]
        return folded.contains("don't") || folded.contains("don’t")
            || folded.split { !$0.isLetter }.contains { negation.contains(String($0)) }
    }
}
