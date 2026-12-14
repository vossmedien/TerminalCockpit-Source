public struct TextUserInput: Codable, Equatable, Sendable {
    public let type: String
    public let text: String
    public let textElements: [JSONValue]

    public init(text: String, textElements: [JSONValue] = []) {
        type = "text"
        self.text = text
        self.textElements = textElements
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case textElements = "text_elements"
    }
}

public struct TurnStartParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let input: [TextUserInput]
    public let model: String?
    public let effort: String?
    public let outputSchema: JSONValue?
    public let clientUserMessageId: String?

    public init(
        threadId: String,
        input: [TextUserInput],
        model: String? = nil,
        effort: String? = nil,
        outputSchema: JSONValue? = nil,
        clientUserMessageId: String? = nil,
    ) {
        self.threadId = threadId
        self.input = input
        self.model = model
        self.effort = effort
        self.outputSchema = outputSchema
        self.clientUserMessageId = clientUserMessageId
    }
}

public struct TurnRecord: Codable, Equatable, Sendable {
    public let id: String
    public let status: JSONValue
    public let items: [JSONValue]
    /// Unix seconds, when the server reports them.
    public let startedAt: Int64?
    public let completedAt: Int64?

    public init(
        id: String, status: JSONValue, items: [JSONValue] = [], startedAt: Int64? = nil, completedAt: Int64? = nil,
    ) {
        self.id = id
        self.status = status
        self.items = items
        self.startedAt = startedAt
        self.completedAt = completedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        status = try container.decode(JSONValue.self, forKey: .status)
        items = try container.decodeIfPresent([JSONValue].self, forKey: .items) ?? []
        startedAt = try? container.decodeIfPresent(Int64.self, forKey: .startedAt)
        completedAt = try? container.decodeIfPresent(Int64.self, forKey: .completedAt)
    }
}

public struct TurnStartResult: Codable, Equatable, Sendable {
    public let turn: TurnRecord
}

public struct TurnInterruptParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let turnId: String

    public init(threadId: String, turnId: String) {
        self.threadId = threadId
        self.turnId = turnId
    }
}

public struct TurnSteerParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let expectedTurnId: String
    public let input: [TextUserInput]
    public let clientUserMessageId: String?

    public init(
        threadId: String,
        expectedTurnId: String,
        input: [TextUserInput],
        clientUserMessageId: String? = nil,
    ) {
        self.threadId = threadId
        self.expectedTurnId = expectedTurnId
        self.input = input
        self.clientUserMessageId = clientUserMessageId
    }
}

public struct TurnSteerResult: Codable, Equatable, Sendable {
    public let turnId: String
}
