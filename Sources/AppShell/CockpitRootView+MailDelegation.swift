import AutomationDomain

extension CockpitRootView {
    func prepareMailWorkRequest(_ request: MailWorkRequest) async throws {
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating,
              let automation,
              projectController.listedProjects.contains(where: {
                  $0.id == request.projectID && projectController.isReachable($0)
              }) else {
            throw AutomationStoreError.invalidInput("Das ausgewählte Zielprojekt ist nicht mehr verfügbar.")
        }
        try await automation.scheduling.prepareMailWorkRequest(request)
        automationSection = .schedules
    }
}
