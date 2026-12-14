extension CockpitRootView {
    var runtimeCapabilitiesReader: RuntimeCapabilitiesController.Reader? {
        guard let commands = sessionCommands else { return nil }
        return { accountID in
            try await commands.runtimeCapabilities(accountID: accountID)
        }
    }
}
