import CodexAPI

extension AccountManagementController {
    func xAIModels(apiKey: String) async -> [CodexModelOption] {
        guard let manager else {
            notice = AccountUIError.unavailable.localizedDescription
            noticeFailed = true
            return []
        }
        do {
            return try await manager.xAIModels(apiKey: apiKey)
        } catch {
            notice = error.localizedDescription
            noticeFailed = true
            return []
        }
    }

    func addXAI(alias: String, apiKey: String, selectedModel: String) async -> Bool {
        await perform {
            guard let manager else { throw AccountUIError.unavailable }
            _ = try await manager.addXAIAccount(alias: alias, apiKey: apiKey, selectedModel: selectedModel)
            notice = String(localized: "xAI-Profil wurde isoliert angelegt.", bundle: .main)
        }
    }
}
