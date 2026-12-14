import CodexAPI
import CodexAppServerClient
import Foundation

public extension AppServerSessionSource {
    func status(refreshToken: Bool) async -> CodexAccountStatus {
        guard let client = try? await appServerConnection() else {
            return .unavailable(message: String(
                localized: "Der Codex-Accountstatus ist momentan nicht erreichbar.",
                bundle: .main,
            ))
        }
        return await AccountStatusReader.read(client: client, refreshToken: refreshToken)
    }

    func startBrowserLogin() async throws -> CodexAccountLoginChallenge {
        let result = try await appServerConnection().startBrowserLogin()
        guard let url = URL(string: result.authUrl), url.scheme == "https" else {
            throw AppServerAccountAuthenticationError.invalidLoginURL
        }
        return .browser(loginID: result.loginId, authorizationURL: url)
    }

    func startDeviceCodeLogin() async throws -> CodexAccountLoginChallenge {
        let result = try await appServerConnection().startDeviceCodeLogin()
        guard let url = URL(string: result.verificationUrl), url.scheme == "https" else {
            throw AppServerAccountAuthenticationError.invalidLoginURL
        }
        return .deviceCode(
            loginID: result.loginId,
            verificationURL: url,
            userCode: result.userCode,
        )
    }

    func waitForLogin(
        loginID: String,
        timeout: Duration,
    ) async -> CodexAccountLoginCompletion {
        guard let client = try? await appServerConnection(),
              let result = await client.waitForAccountLogin(loginID: loginID, timeout: timeout)
        else { return .timedOut }
        return result.success
            ? .succeeded
            : .failed(message: result.error ?? String(
                localized: "Die Anmeldung wurde nicht abgeschlossen.",
                bundle: .main,
            ))
    }

    func cancelLogin(loginID: String) async throws {
        _ = try await appServerConnection().cancelAccountLogin(loginID: loginID)
    }

    func logout() async throws {
        try await appServerConnection().logoutAccount()
    }
}
