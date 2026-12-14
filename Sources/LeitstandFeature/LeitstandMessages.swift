import Foundation

// Mac -> Relay messages. Field names mirror `protocol/src/index.ts`.

public struct LeitstandHello: Codable, Sendable, Equatable {
    public struct Mac: Codable, Sendable, Equatable {
        public var name: String
        public var build: String
    }

    public var type = "hello"
    public var protocolVersion: Int
    public var mac: Mac

    enum CodingKeys: String, CodingKey {
        case type = "t", mac
        case protocolVersion = "protocol"
    }

    public init(name: String, build: String, protocolVersion: Int = leitstandProtocolVersion) {
        self.protocolVersion = protocolVersion
        mac = Mac(name: name, build: build)
    }
}

/// Sealed companion records for the paired iPhone (ADR 0064, point 8); the relay passes `data` on unread.
public struct LeitstandCompanionFrame: Codable, Sendable, Equatable {
    public var type = "companion"
    public var data: String

    enum CodingKeys: String, CodingKey { case type = "t", data }

    public init(data: String) {
        self.data = data
    }
}

public struct LeitstandSnapshot: Encodable, Sendable {
    public var type = "snapshot"
    public var area: LeitstandArea
    public var epoch: String
    public var seq: Int
    /// Rows in display order.
    public var rows: [any LeitstandRow]

    enum CodingKeys: String, CodingKey { case type = "t", area, epoch, seq, rows }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(area, forKey: .area)
        try container.encode(epoch, forKey: .epoch)
        try container.encode(seq, forKey: .seq)
        var list = container.nestedUnkeyedContainer(forKey: .rows)
        for row in rows {
            try list.encode(row)
        }
    }
}

public struct LeitstandDelta: Encodable, Sendable {
    public var type = "delta"
    public var area: LeitstandArea
    public var epoch: String
    /// The sequence this delta applies to; the result is base + 1.
    public var base: Int
    public var upserted: [any LeitstandRow]
    public var removed: [String]
    /// Full order, only when it changed.
    public var order: [String]?

    enum CodingKeys: String, CodingKey { case type = "t", area, epoch, base, upserted, removed, order }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(area, forKey: .area)
        try container.encode(epoch, forKey: .epoch)
        try container.encode(base, forKey: .base)
        var list = container.nestedUnkeyedContainer(forKey: .upserted)
        for row in upserted {
            try list.encode(row)
        }
        try container.encode(removed, forKey: .removed)
        try container.encodeIfPresent(order, forKey: .order)
    }
}

public enum LeitstandAreaMessage: Encodable, Sendable {
    case snapshot(LeitstandSnapshot)
    case delta(LeitstandDelta)

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case let .snapshot(value): try value.encode(to: encoder)
        case let .delta(value): try value.encode(to: encoder)
        }
    }
}

/// Numbers only, once a minute.
public struct LeitstandKPI: Codable, Sendable, Equatable {
    public var type = "kpi"
    public var at: Date
    public var values: [String: Double]

    enum CodingKeys: String, CodingKey { case type = "t", at, values }

    public init(at: Date, values: [String: Double]) {
        self.at = at
        self.values = values
    }
}

public enum LeitstandEventKind: String, Codable, Sendable {
    case completion
    case questionOpened = "question_opened"
    case questionAnswered = "question_answered"
    case delegationStarted = "delegation_started"
    case limitSwitch = "limit_switch"
}

/// History event. No free text by contract.
public struct LeitstandEvent: Codable, Sendable, Equatable {
    public var type = "event"
    public var at: Date
    public var kind: LeitstandEventKind
    public var project: String?
    public var sessionID: String?
    /// Seconds for durations, otherwise a count.
    public var value: Double?

    enum CodingKeys: String, CodingKey { case type = "t", at, kind, project, sessionID, value }

    public init(
        at: Date, kind: LeitstandEventKind, project: String? = nil, sessionID: String? = nil, value: Double? = nil,
    ) {
        self.at = at
        self.kind = kind
        self.project = project
        self.sessionID = sessionID
        self.value = value
    }
}

public struct LeitstandCommandResult: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case done, rejected, failed }

    public var state: State
    /// Machine-readable: not_permitted, target_gone, malformed, failed, unclear_whether_ran ...
    public var reason: String?
    /// One sentence for the user.
    public var message: String?

    public init(state: State, reason: String? = nil, message: String? = nil) {
        self.state = state
        self.reason = reason
        self.message = message
    }

    public static let done = LeitstandCommandResult(state: .done)

    public static func rejected(_ reason: String, _ message: String? = nil) -> Self {
        Self(state: .rejected, reason: reason, message: message)
    }

    public static func failed(_ reason: String, _ message: String? = nil) -> Self {
        Self(state: .failed, reason: reason, message: message)
    }
}

/// Wire form of a command result.
struct LeitstandResultMessage: Encodable {
    var type = "result"
    var id: String
    var state: LeitstandCommandResult.State
    var reason: String?
    var message: String?

    enum CodingKeys: String, CodingKey { case type = "t", id, state, reason, message }

    init(id: String, result: LeitstandCommandResult) {
        self.id = id
        state = result.state
        reason = result.reason
        message = result.message
    }
}
