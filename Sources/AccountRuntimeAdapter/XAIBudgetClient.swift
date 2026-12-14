import Foundation

public struct XAIBudget: Equatable, Sendable {
    /// Signed USD cents from total.val. Purchases are negative, spend positive.
    public let ledgerCents: Int64
    public var prepaidUSD: Decimal {
        -Decimal(ledgerCents) / 100
    }

    public init(ledgerCents: Int64) {
        self.ledgerCents = ledgerCents
    }
}

/// A postpaid limit is neither prepaid credit nor remaining spending capacity.
public struct XAIPostpaidLimits: Equatable, Sendable {
    public let softUSD: Decimal?
    public let effectiveUSD: Decimal?
    public let effectiveHardUSD: Decimal?
}

/// Read-only management API; never falls back to the ordinary inference key.
public struct XAIBudgetClient: Sendable {
    public typealias Transport = XAIModelsClient.Transport
    static let maximumBytes = 64 * 1024
    private let teamID: String
    private let credential: @Sendable () async -> String?
    private let transport: Transport

    public init(
        teamID: String, credential: (@Sendable () async -> String?)? = nil, transport: Transport? = nil,
    ) {
        self.teamID = teamID
        self.credential = credential ?? { await ProviderBudgetKeyReader.read(.xAIManagement) }
        self.transport = transport ?? XAITransport.live(maximumBytes: Self.maximumBytes)
    }

    public func read() async throws -> XAIBudget {
        try await Self.decode(data(path: "prepaid/balance"))
    }

    /// Optional separate read. No usage/remaining amount is derived from these limits.
    public func readPostpaidLimits() async throws -> XAIPostpaidLimits {
        try await Self.decodePostpaidLimits(data(path: "postpaid/spending-limits"))
    }

    private func data(path: String) async throws -> Data {
        guard !teamID.isEmpty, teamID.utf8.count <= 128, teamID.utf8.allSatisfy({
            (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0)
                || $0 == 45 || $0 == 95
        }), let url = URL(string: "https://management-api.x.ai/v1/billing/teams/\(teamID)/\(path)") else {
            throw ProviderBudgetError.credential("xAI Management (Team-ID)")
        }
        guard let key = await credential() else { throw ProviderBudgetError.credential("xAI Management") }
        return try await XAIRequest.read(
            url: url, key: key, provider: "xAI Management", maximumBytes: Self.maximumBytes, transport: transport,
        )
    }

    public static func decode(_ data: Data) throws -> XAIBudget {
        do {
            guard data.count <= maximumBytes else { throw ProviderBudgetError.response("xAI Management") }
            let value = try JSONDecoder().decode(BalanceResponse.self, from: data)
            return try XAIBudget(ledgerCents: cents(value.total))
        } catch {
            throw ProviderBudgetError.response("xAI Management")
        }
    }

    public static func decodePostpaidLimits(_ data: Data) throws -> XAIPostpaidLimits {
        do {
            guard data.count <= maximumBytes else { throw ProviderBudgetError.response("xAI Management") }
            let value = try JSONDecoder().decode(LimitsResponse.self, from: data).spendingLimits
            return try XAIPostpaidLimits(
                softUSD: value.softSl.map { try dollars($0) },
                effectiveUSD: value.effectiveSl.map { try dollars($0) },
                effectiveHardUSD: value.effectiveHardSl.map { try dollars($0) },
            )
        } catch {
            throw ProviderBudgetError.response("xAI Management")
        }
    }

    private static func cents(_ value: Cents) throws -> Int64 {
        let text = value.val
        let digits = text.hasPrefix("-") ? text.dropFirst() : text[...]
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              let result = Int64(text) else { throw ProviderBudgetError.response("xAI Management") }
        return result
    }

    private static func dollars(_ value: Cents) throws -> Decimal {
        let amount = try cents(value)
        guard amount >= 0 else { throw ProviderBudgetError.response("xAI Management") }
        return Decimal(amount) / 100
    }

    private struct Cents: Decodable { let val: String }
    private struct BalanceResponse: Decodable { let total: Cents }
    private struct LimitsResponse: Decodable { let spendingLimits: Limits }
    private struct Limits: Decodable {
        let softSl: Cents?
        let effectiveSl: Cents?
        let effectiveHardSl: Cents?
    }
}
