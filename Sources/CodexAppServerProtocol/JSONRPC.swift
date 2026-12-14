import Foundation

public struct JSONRPCRequest: Encodable, Sendable {
    public let method: String
    public let id: Int
    public let params: JSONValue?

    public init(method: String, id: Int, params: JSONValue?) {
        self.method = method
        self.id = id
        self.params = params
    }
}

public struct JSONRPCNotification: Encodable, Sendable {
    public let method: String
    public let params: JSONValue?

    public init(method: String, params: JSONValue?) {
        self.method = method
        self.params = params
    }
}

public enum JSONRPCRequestID: Codable, Equatable, Hashable, Sendable {
    case integer(Int64)
    case string(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let integer = try? container.decode(Int64.self) {
            self = .integer(integer)
        } else {
            self = try .string(container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .integer(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        }
    }

    public var integerValue: Int? {
        guard case let .integer(value) = self, let integer = Int(exactly: value) else { return nil }
        return integer
    }
}

public struct JSONRPCResponse: Encodable, Sendable {
    public let id: JSONRPCRequestID
    public let result: JSONValue

    public init(id: JSONRPCRequestID, result: JSONValue) {
        self.id = id
        self.result = result
    }
}

public struct JSONRPCErrorResponse: Encodable, Sendable {
    public let id: JSONRPCRequestID
    public let error: JSONRPCErrorPayload

    public init(id: JSONRPCRequestID, error: JSONRPCErrorPayload) {
        self.id = id
        self.error = error
    }
}

public struct JSONRPCErrorPayload: Codable, Equatable, Sendable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct JSONRPCWireMessage: Decodable, Sendable {
    public let id: JSONRPCRequestID?
    public let result: JSONValue?
    public let error: JSONRPCErrorPayload?
    public let method: String?
    public let params: JSONValue?
}

public struct AppServerNotification: Equatable, Sendable {
    public let method: String
    public let params: JSONValue?
    public let requestID: JSONRPCRequestID?

    public init(method: String, params: JSONValue?, requestID: JSONRPCRequestID? = nil) {
        self.method = method
        self.params = params
        self.requestID = requestID
    }
}

public struct EmptyParams: Codable, Equatable, Sendable {
    public init() {}
}

public struct EmptyResult: Codable, Equatable, Sendable {
    public init() {}
}
