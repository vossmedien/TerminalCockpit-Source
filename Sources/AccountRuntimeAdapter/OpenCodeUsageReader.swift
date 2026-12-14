import CodexAPI
import Foundation
import SQLite3

/// The OpenCode Go allowance from the OpenCode Console. The login belongs to the CLI's
/// isolated Cockpit profile; this reader only reads its active console credential and never
/// writes or refreshes it. OpenCode keeps the key in its own SQLite database.
public struct OpenCodeUsageReader: CodexUsageReading {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let credential: @Sendable () async -> String?
    private let transport: Transport

    public init(home: URL) {
        self.init(credential: {
            await Task.detached(priority: .utility) {
                OpenCodeCredentialStore.access(home: home, now: Date())?.token
            }.value
        })
    }

    init(
        credential: @escaping @Sendable () async -> String?,
        transport: Transport? = nil,
    ) {
        self.credential = credential
        self.transport = transport ?? ProviderBudgetTransport.live()
    }

    public func readUsage() async throws -> CodexUsageSnapshot {
        guard let token = await credential(), !token.isEmpty else {
            // Free Zen models need no login; an optional Go login is not an auth error.
            return Self.unauthenticatedSnapshot(now: Date())
        }
        guard let url = URL(string: "https://console.opencode.ai/api/go/status") else {
            throw ProviderBudgetError.response("OpenCode")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw ProviderBudgetError.response("OpenCode") }
        switch http.statusCode {
        case 200:
            guard data.count < 65536 else { throw ProviderBudgetError.response("OpenCode") }
            return try Self.snapshot(Self.decode(data), now: Date())
        case 401, 403:
            throw CodexUsageReadError.authenticationRequired(message:
                "OpenCode hat die Anmeldung im isolierten Profil abgelehnt. Bitte dort erneut anmelden.")
        case 404:
            // A valid console login without a Go subscription: Zen models stay usable,
            // but there is no paid allowance to report.
            return Self.snapshot(nil, now: Date())
        default:
            throw ProviderBudgetError.response("OpenCode")
        }
    }

    public func waitForUsageUpdate(timeout: Duration) async -> Bool {
        try? await Task.sleep(for: timeout)
        return false
    }

    /// A fast existence check for the account dialog; the full read still validates expiry.
    public static func hasActiveCredential(home: URL, now: Date = Date()) -> Bool {
        OpenCodeCredentialStore.access(home: home, now: now) != nil
    }

    static func decode(_ data: Data) throws -> OpenCodeGoStatus {
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(OpenCodeGoStatus.self, from: data)
        } catch {
            throw ProviderBudgetError.response("OpenCode")
        }
    }

    static func unauthenticatedSnapshot(now: Date) -> CodexUsageSnapshot {
        CodexUsageSnapshot(
            limitName: "OpenCode", plan: nil, primary: nil, secondary: nil,
            source: "OpenCode · nicht angemeldet · Zen-Gratismodelle ohne Kontingent",
            fetchedAt: now, staleAt: now.addingTimeInterval(300),
        )
    }

    static func snapshot(_ status: OpenCodeGoStatus?, now: Date) -> CodexUsageSnapshot {
        guard let status, let access = status.access else {
            return CodexUsageSnapshot(
                limitName: "OpenCode", plan: nil, primary: nil, secondary: nil,
                source: "OpenCode · kein Go-Abo · Zen-Gratismodelle ohne Kontingent",
                fetchedAt: now, staleAt: now.addingTimeInterval(300),
            )
        }
        let plan = status.product == "go-plus" ? "Go Plus" : status.product == "go" ? "Go" : status.product
        var source = "OpenCode · Go-Kontingent · console.opencode.ai/api/go/status"
        if access.cancelAtPeriodEnd, let endsAt = access.endsAt {
            source += " · gekündigt, läuft bis \(endsAt.formatted(date: .abbreviated, time: .omitted))"
        }
        return CodexUsageSnapshot(
            limitName: "OpenCode \(plan)",
            plan: access.cancelAtPeriodEnd ? "\(plan) · gekündigt" : plan,
            primary: window(access.meters.fiveHour, minutes: 300),
            secondary: window(access.meters.week, minutes: 10080),
            source: source,
            fetchedAt: now, staleAt: now.addingTimeInterval(300),
            extraWindows: [
                window(access.meters.month, minutes: 43200).map {
                    CodexLabeledUsageWindow(label: "Monat", window: $0, countsAsPlanLimit: true)
                },
            ].compactMap(\.self),
        )
    }

    private static func window(_ meter: OpenCodeGoStatus.Meter?, minutes: Int?) -> CodexUsageWindow? {
        guard let meter, meter.limitMicroCents > 0, meter.usedMicroCents >= 0 else { return nil }
        let percent = min(100, max(0, 100 * Double(meter.usedMicroCents) / Double(meter.limitMicroCents)))
        return CodexUsageWindow(usedPercent: percent, windowDurationMinutes: minutes, resetsAt: meter.resetsAt)
    }
}

struct OpenCodeGoStatus: Decodable, Equatable, Sendable {
    struct Meter: Decodable, Equatable, Sendable {
        let limitMicroCents: Int64
        let usedMicroCents: Int64
        let resetsAt: Date?
    }

    struct Access: Decodable, Equatable, Sendable {
        struct Meters: Decodable, Equatable, Sendable {
            let fiveHour: Meter?
            let week: Meter?
            let month: Meter?
        }

        let endsAt: Date?
        let cancelAtPeriodEnd: Bool
        let meters: Meters
    }

    let product: String
    let access: Access?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        product = try container.decode(String.self, forKey: .product)
        access = try container.decodeIfPresent(Access.self, forKey: .access)
    }

    private enum CodingKeys: String, CodingKey {
        case product, access
    }
}

extension OpenCodeGoStatus.Access {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        endsAt = try OpenCodeDateParser.date(container.decodeIfPresent(String.self, forKey: .endsAt))
        cancelAtPeriodEnd = try container.decodeIfPresent(Bool.self, forKey: .cancelAtPeriodEnd) ?? false
        meters = try container.decodeIfPresent(Meters.self, forKey: .meters) ?? Meters(
            fiveHour: nil, week: nil, month: nil,
        )
    }

    private enum CodingKeys: String, CodingKey {
        case endsAt, cancelAtPeriodEnd, meters
    }
}

extension OpenCodeGoStatus.Meter {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        limitMicroCents = try Self.amount(container.decodeIfPresent(String.self, forKey: .limitMicroCents)) ?? 0
        usedMicroCents = try Self.amount(container.decodeIfPresent(String.self, forKey: .usedMicroCents)) ?? 0
        resetsAt = try Self.date(container.decodeIfPresent(String.self, forKey: .resetsAt))
    }

    private enum CodingKeys: String, CodingKey {
        case limitMicroCents, usedMicroCents, resetsAt
    }

    private static func amount(_ value: String?) -> Int64? {
        guard let value, let amount = Int64(value) else { return nil }
        return amount
    }

    private static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        return OpenCodeDateParser.date(value)
    }
}

extension OpenCodeGoStatus.Access.Meters {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try container.decodeIfPresent(OpenCodeGoStatus.Meter.self, forKey: .fiveHour)
        week = try container.decodeIfPresent(OpenCodeGoStatus.Meter.self, forKey: .week)
        month = try container.decodeIfPresent(OpenCodeGoStatus.Meter.self, forKey: .month)
    }

    private enum CodingKeys: String, CodingKey {
        case fiveHour, week, month
    }
}

private enum OpenCodeDateParser {
    static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: value) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }
}
