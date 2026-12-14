import SwiftUI

extension AccountManagementView {
    var addAccountBar: some View {
        AccountProviderAddBar(
            alias: $newAlias,
            addOpenAI: addAccount,
            addDeepSeek: {
                controller.notice = nil
                showsDeepSeekSetup = true
            },
            addXAI: {
                controller.notice = nil
                showsXAISetup = true
            },
            addOpenCode: { name in
                openCodeOutcome(String(
                    localized: "OpenCode-Konto „\(name)“ wurde angelegt; die Anmeldung folgt.",
                    bundle: .main,
                )) {
                    await OpenCodeAccountsController.shared.add(alias: name)
                }
            },
            connectLocalCodex: controller.accounts.contains { $0.homeKind == .existingLocal }
                ? nil : { showsLocalConnection = true },
            addClaude: { name in
                claudeOutcome(String(
                    localized: "Claude-Konto „\(name)“ wurde angelegt und angemeldet.",
                    bundle: .main,
                )) {
                    await ClaudeAccountsController.shared.add(alias: name)
                }
            },
            connectLocalClaude: {
                claudeOutcome(String(localized: "Die lokale Claude-Code-Anmeldung wurde verbunden.", bundle: .main)) {
                    await ClaudeAccountsController.shared.addLocal()
                }
            },
            addAntigravity: { name in
                antigravityOutcome(String(
                    localized:
                    "Google-AI-Konto „\(name)“ wurde isoliert angelegt; bitte im Terminal mit `agy` anmelden.",
                    bundle: .main,
                )) {
                    await AntigravityAccountsController.shared.add(alias: name)
                }
            },
            connectLocalAntigravity: {
                antigravityOutcome(String(
                    localized: "Die lokale Antigravity-Anmeldung (~/.gemini) wurde verbunden.",
                    bundle: .main,
                )) {
                    await AntigravityAccountsController.shared.addLocal()
                }
            },
        )
        .disabled(controller.isWorking)
    }

    /// Claude's own notice is its failure; without one the action reached its end.
    private func claudeOutcome(_ success: String, _ action: @escaping @MainActor () async -> Void) {
        let claude = ClaudeAccountsController.shared
        claude.notice = nil
        Task {
            await action()
            if let failure = claude.notice {
                controller.notice = failure
                controller.noticeFailed = true
            } else {
                controller.notice = success
            }
        }
    }

    /// The OpenCode controller reports its own failure in `notice`; a `false` result keeps it.
    private func openCodeOutcome(
        _ success: String, _ action: @escaping @MainActor () async -> Bool,
    ) {
        let openCode = OpenCodeAccountsController.shared
        openCode.notice = nil
        Task {
            let added = await action()
            if let failure = openCode.notice {
                controller.notice = failure
                controller.noticeFailed = !added
            } else {
                controller.notice = success
            }
        }
    }

    private func antigravityOutcome(
        _ success: String, _ action: @escaping @MainActor () async -> Bool,
    ) {
        let antigravity = AntigravityAccountsController.shared
        antigravity.notice = nil
        Task {
            let added = await action()
            if let failure = antigravity.notice {
                controller.notice = failure
                controller.noticeFailed = !added
            } else {
                controller.notice = success
            }
        }
    }
}
