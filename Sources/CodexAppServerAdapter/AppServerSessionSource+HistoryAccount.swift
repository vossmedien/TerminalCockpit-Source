import CodexAPI
import CodexAppServerClient
import Foundation

extension AppServerSessionSource {
    func isolatedHandoffSource() -> AppServerSessionSource {
        AppServerSessionSource(
            account: account, executableURL: executableURL, profile: profile,
            expectedProviderAccountID: expectedProviderAccountID,
        )
    }

    /// The split-storage command source must authenticate as its requested native account.
    func validateHistoryAccount(_ client: CodexAppServerClient) async throws {
        guard let expectedProviderAccountID else { return }
        do {
            let account = try await client.readAccount(refreshToken: false)
            guard !expectedProviderAccountID.isEmpty, account.requiresOpenaiAuth,
                  account.account?.type == "chatgpt",
                  account.workspaceRouting?.chatgptAccountId == expectedProviderAccountID
            else { throw CodexThreadTransferError.targetCannotReadThread }
        } catch {
            _ = await client.stop()
            throw error
        }
    }
}
