extension CockpitRootView {
    func configureAPIAccountNavigation() {
        guard isPrimaryWindow else {
            if CockpitAPIAccountNavigation.ownerID == windowIDRaw {
                CockpitAPIAccountNavigation.ownerID = nil
                CockpitAPIAccountNavigation.openAccounts = nil
            }
            return
        }
        CockpitAPIAccountNavigation.ownerID = windowIDRaw
        CockpitAPIAccountNavigation.openAccounts = openAPIAccounts
    }

    /// Present only after the parent sheet's actual dismissal, including the quick-chat path.
    private func openAPIAccounts() {
        guard isPrimaryWindow else { return }
        if showsQuickChat || showsOrchestration || showsSettings {
            opensAccountsAfterParentDismissal = true
            showsQuickChat = false
            showsOrchestration = false
            showsSettings = false
        } else {
            showsAccounts = true
        }
    }
}
