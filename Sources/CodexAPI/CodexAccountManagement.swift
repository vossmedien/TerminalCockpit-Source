import CoreDomain
import Foundation

public struct CodexAccountIdentity: Equatable, Sendable {
    public let authenticationType: String
    public let email: String?
    public let plan: String?
    public let providerAccountID: String?

    public init(authenticationType: String, email: String?, plan: String?, providerAccountID: String? = nil) {
        self.authenticationType = authenticationType
        self.email = email
        self.plan = plan
        self.providerAccountID = providerAccountID
    }
}

public enum CodexAccountStatus: Equatable, Sendable {
    case signedIn(CodexAccountIdentity)
    /// Codex uses provider-managed authentication. This does not prove that its credentials work.
    case providerManaged
    case reauthenticationRequired(message: String)
    case unavailable(message: String)

    public var permitsSessionCreation: Bool {
        switch self {
        case .signedIn, .providerManaged: true
        case .reauthenticationRequired, .unavailable: false
        }
    }
}

public enum CodexAccountLoginChallenge: Equatable, Sendable {
    case browser(loginID: String, authorizationURL: URL)
    case deviceCode(loginID: String, verificationURL: URL, userCode: String)

    public var loginID: String {
        switch self {
        case let .browser(loginID, _), let .deviceCode(loginID, _, _): loginID
        }
    }
}

public enum CodexAccountLoginCompletion: Equatable, Sendable {
    case succeeded
    case failed(message: String)
    case timedOut
}

public protocol CodexAccountAuthenticating: Sendable {
    func status(refreshToken: Bool) async -> CodexAccountStatus
    func startBrowserLogin() async throws -> CodexAccountLoginChallenge
    func startDeviceCodeLogin() async throws -> CodexAccountLoginChallenge
    func waitForLogin(loginID: String, timeout: Duration) async -> CodexAccountLoginCompletion
    func cancelLogin(loginID: String) async throws
    func logout() async throws
    func stop() async
}
