import Foundation

/// What `claude auth status --json` reports for one configuration directory.
///
/// Besides the login, Claude Code 2.1.330 names the plan (`subscriptionType` such as "max",
/// `planTier` such as "max_20x"), the organization (`orgName`, `orgId`) and where requests go
/// (`apiProvider`, e.g. "firstParty"). Those extras are optional: an older CLI or an unexpected
/// type leaves them nil and never makes the status unreadable (`AccountInfoSnapshot`, ADR 0069).
public struct ClaudeAuthStatus: Decodable, Equatable, Sendable {
    public let loggedIn: Bool
    public let email: String?
    public let subscriptionType: String?
    public let authMethod: String?
    /// When a subscription login ends for good (about 30 days after the browser sign-in). The CLI
    /// keeps reporting `loggedIn` past it, so only this date tells an expired login (TC#98).
    public let loginExpiresAt: Date?
    public let planTier: String?
    public let orgName: String?
    public let orgId: String?
    public let apiProvider: String?

    public init(
        loggedIn: Bool, email: String?, subscriptionType: String?, authMethod: String?, loginExpiresAt: Date? = nil,
        planTier: String? = nil, orgName: String? = nil, orgId: String? = nil, apiProvider: String? = nil,
    ) {
        self.loggedIn = loggedIn
        self.email = email
        self.subscriptionType = subscriptionType
        self.authMethod = authMethod
        self.loginExpiresAt = loginExpiresAt
        self.planTier = planTier
        self.orgName = orgName
        self.orgId = orgId
        self.apiProvider = apiProvider
    }

    private enum CodingKeys: String, CodingKey {
        case loggedIn, email, subscriptionType, authMethod, loginExpiresAt, planTier, orgName, orgId, apiProvider
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        loggedIn = try container.decode(Bool.self, forKey: .loggedIn)
        email = try? container.decodeIfPresent(String.self, forKey: .email)
        subscriptionType = try? container.decodeIfPresent(String.self, forKey: .subscriptionType)
        authMethod = try? container.decodeIfPresent(String.self, forKey: .authMethod)
        planTier = try? container.decodeIfPresent(String.self, forKey: .planTier)
        orgName = try? container.decodeIfPresent(String.self, forKey: .orgName)
        orgId = try? container.decodeIfPresent(String.self, forKey: .orgId)
        apiProvider = try? container.decodeIfPresent(String.self, forKey: .apiProvider)
        if let text = try? container.decodeIfPresent(String.self, forKey: .loginExpiresAt) {
            // A date the parser does not know must not read as "no end": the status is then unreadable.
            guard let date = Self.date(text) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .loginExpiresAt, in: container, debugDescription: "Unknown date format: \(text)",
                )
            }
            loginExpiresAt = date
        } else if let number = try? container.decodeIfPresent(Double.self, forKey: .loginExpiresAt) {
            // Epoch milliseconds as the keychain stores `expiresAt`; a smaller number is seconds, 0 none.
            loginExpiresAt = number > 0 ? Date(timeIntervalSince1970: number > 1e11 ? number / 1000 : number) : nil
        } else if container.contains(.loginExpiresAt), try !container.decodeNil(forKey: .loginExpiresAt) {
            throw DecodingError.dataCorruptedError(
                forKey: .loginExpiresAt, in: container, debugDescription: "Unknown expiry value",
            )
        } else {
            loginExpiresAt = nil
        }
    }

    /// ISO 8601 as the CLI writes it ("2026-12-16T07:02:05.145Z"), with or without fractional seconds.
    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
