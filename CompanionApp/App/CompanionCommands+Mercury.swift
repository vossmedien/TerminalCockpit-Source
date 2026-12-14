import CompanionAPI

extension CompanionCommands {
    func acceptsOriginalWireFormat(_ command: CompanionCommand) -> Bool {
        guard command.targetBinding == nil || !command.action.usesLegacyWireFormat else {
            recordDeliveryFailure(String(localized: "Gebundener Befehl braucht den aktuellen Mac-Steuerport"))
            return false
        }
        return true
    }

    func acceptsChatTarget(
        _ target: CompanionSessionBinding?, projectRequest: CompanionProjectChatRequest?,
    ) -> Bool {
        guard target == nil || target?.isCurrent() == true else {
            recordDeliveryFailure(String(localized: "Projektbindung veraltet – zuerst aktualisieren"))
            return false
        }
        guard let projectRequest else { return true }
        guard target == nil, projectRequest.isCurrent(),
              sync.heartbeat.map({ !$0.isStale() && $0.accessLevel >= .steer }) == true,
              let project = project(offering: projectRequest),
              // One first start at a time; an existing lead takes several messages.
              project.takesLeadMessages || !outbox.contains(where: {
                  $0.projectRequest?.assignmentID == projectRequest.assignmentID && !CompanionChatRetention
                      .isSettled($0)
              }) else {
            recordDeliveryFailure(String(localized: "Originalauftrag oder Projektfreigabe zuerst am Mac prüfen"))
            return false
        }
        return true
    }

    func project(offering request: CompanionProjectChatRequest) -> CompanionProjectCoordinationSnapshot? {
        sync.orchestrator?.projects?.first { $0.chatRequest() == request }
    }
}
