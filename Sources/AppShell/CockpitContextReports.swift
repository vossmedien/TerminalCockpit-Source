import AccountFeature
import ClaudeCLIAdapter
import Foundation
import InstructionFeature

extension CockpitRootView {
    /// Measures every Codex and Claude account off the main thread.
    func contextReports() async -> [ContextFootprintReport] {
        // The connected local login runs Codex with the user's HOME (CodexRuntimeProfile), the rest with CodexHome.
        let codex = accountController.accounts.map {
            ($0.alias, $0.location.codexHome, $0.location.homeKind == .existingLocal)
        }
        let claude = ClaudeAccountsController.shared.accounts.map { account in
            (account.alias, ClaudeAccountsController.shared.configurationDirectory(for: account.id))
        }
        return await Task.detached(priority: .utility) {
            let home = URL(fileURLWithPath: NSHomeDirectory())
            return codex.map { name, codexHome, usesUserHome in
                ContextFootprintScanner.codex(accountName: name, codexHome: codexHome, home: usesUserHome ? home : nil)
            }
                + claude.map { name, directory in
                    ContextFootprintScanner.claude(
                        accountName: name, configuration: directory ?? home.appendingPathComponent(".claude"),
                        isLocal: directory == nil,
                    )
                }
        }.value
    }
}
