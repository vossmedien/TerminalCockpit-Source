import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation

public actor AppServerAccountAuthenticator: CodexAccountAuthenticating {
    private let executableURL: URL
    private let profile: CodexRuntimeProfile
    private var client: CodexAppServerClient?

    public init(executableURL: URL, profile: CodexRuntimeProfile) {
        self.executableURL = executableURL
        self.profile = profile
    }

    public func status(refreshToken: Bool) async -> CodexAccountStatus {
        guard let client = await connectionOrNil() else {
            return .unavailable(message: String(
                localized: "Der Codex-Accountstatus ist momentan nicht erreichbar.",
                bundle: .main,
            ))
        }
        return await AccountStatusReader.read(client: client, refreshToken: refreshToken)
    }

    public func startBrowserLogin() async throws -> CodexAccountLoginChallenge {
        let result = try await connection().startBrowserLogin()
        guard let url = URL(string: result.authUrl), url.scheme == "https" else {
            throw AppServerAccountAuthenticationError.invalidLoginURL
        }
        return .browser(loginID: result.loginId, authorizationURL: url)
    }

    public func startDeviceCodeLogin() async throws -> CodexAccountLoginChallenge {
        let result = try await connection().startDeviceCodeLogin()
        guard let url = URL(string: result.verificationUrl), url.scheme == "https" else {
            throw AppServerAccountAuthenticationError.invalidLoginURL
        }
        return .deviceCode(
            loginID: result.loginId,
            verificationURL: url,
            userCode: result.userCode,
        )
    }

    public func waitForLogin(
        loginID: String,
        timeout: Duration,
    ) async -> CodexAccountLoginCompletion {
        guard let connection = await connectionOrNil(),
              let result = await connection.waitForAccountLogin(loginID: loginID, timeout: timeout)
        else {
            return .timedOut
        }
        guard result.success else {
            return .failed(message: result.error ?? String(
                localized: "Die Anmeldung wurde nicht abgeschlossen.",
                bundle: .main,
            ))
        }
        return .succeeded
    }

    public func cancelLogin(loginID: String) async throws {
        _ = try await connection().cancelAccountLogin(loginID: loginID)
    }

    public func logout() async throws {
        try await connection().logoutAccount()
    }

    public func stop() async {
        await client?.stop()
        client = nil
    }
}

private extension AppServerAccountAuthenticator {
    func connectionOrNil() async -> CodexAppServerClient? {
        try? await connection()
    }

    func connection() async throws -> CodexAppServerClient {
        if let client {
            return client
        }
        let connected = try await CodexAppServerClient.connect(
            executableURL: executableURL,
            profile: profile,
            clientInfo: AppServerClientInfo(
                name: "terminal_cockpit_accounts",
                title: "Terminal Cockpit Accounts",
                version: "0.4.1",
            ),
        )
        client = connected
        return connected
    }
}

public enum AppServerAccountAuthenticationError: LocalizedError, Sendable {
    case invalidLoginURL

    public var errorDescription: String? {
        String(localized: "Codex hat keine gültige HTTPS-Anmeldeadresse geliefert.", bundle: .main)
    }
}
