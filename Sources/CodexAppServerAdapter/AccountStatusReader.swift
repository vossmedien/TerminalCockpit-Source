import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

enum AccountStatusReader {
    static func read(
        client: CodexAppServerClient,
        refreshToken: Bool,
    ) async -> CodexAccountStatus {
        do {
            return try await map(client.readAccount(refreshToken: refreshToken))
        } catch where refreshToken {
            do {
                return try await map(client.readAccount(refreshToken: false))
            } catch {
                return .unavailable(message: String(
                    localized: "Der Codex-Accountstatus ist momentan nicht erreichbar.",
                    bundle: .main,
                ))
            }
        } catch {
            return .unavailable(message: String(
                localized: "Der Codex-Accountstatus ist momentan nicht erreichbar.",
                bundle: .main,
            ))
        }
    }

    static func map(_ response: AccountReadResult) -> CodexAccountStatus {
        guard response.requiresOpenaiAuth else { return .providerManaged }
        guard let account = response.account else {
            return .reauthenticationRequired(
                message: String(
                    localized: "Die Anmeldung ist abgelaufen. Bitte diesen Account erneut anmelden.",
                    bundle: .main,
                ),
            )
        }
        return .signedIn(CodexAccountIdentity(
            authenticationType: account.type,
            email: account.email,
            plan: account.planType,
            providerAccountID: response.workspaceRouting?.chatgptAccountId,
        ))
    }
}
