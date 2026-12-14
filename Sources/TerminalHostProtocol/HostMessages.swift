import Foundation

/// Requests on the host socket. `open` and `list`, `signal` are answered on the same connection;
/// `attach` turns the connection into the terminal stream of one session.
public struct HostRequest: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case open
        /// Returns an existing live session and its replay, without ever spawning a process.
        case reopen
        case attach
        case signal
        case list
        case resources
        case reserveStart, startStatus, beginStart, finishStart, cancelStart, watchStart
    }

    public var operation: Operation
    public var key: String?
    public var executable: String?
    public var arguments: [String]?
    /// Complete `KEY=value` entries; the host adds nothing of its own.
    public var environment: [String]?
    public var directory: String?
    public var columns: Int?
    public var rows: Int?
    /// Output offset from which an attach stream starts.
    public var offset: UInt64?
    public var signal: Int32?
    /// `signal`/`attach` only this process; another one under the key (a reopen) stays untouched.
    /// Hosts before TC#84's review ignore it on `attach`.
    public var expectedProcessIdentifier: Int32?
    /// Retained for compatibility with older hosts. Current hosts never end a session automatically.
    public var orphanGrace: Double?
    public var startRequest: HostStartRequest?
    public var startTicket: HostStartTicket?
    public var expectedHostGeneration: UUID?

    public init(operation: Operation, key: String? = nil) {
        self.operation = operation
        self.key = key
    }

    /// A request bound to one process does not reach another one under the same key.
    public func applies(to processIdentifier: Int32) -> Bool {
        expectedProcessIdentifier.map { $0 == processIdentifier } ?? true
    }
}

public struct HostSessionInfo: Codable, Equatable, Sendable {
    public var key: String
    public var processIdentifier: Int32
    public var attached: Bool
    public var outputBytes: UInt64

    public init(key: String, processIdentifier: Int32, attached: Bool, outputBytes: UInt64) {
        self.key = key
        self.processIdentifier = processIdentifier
        self.attached = attached
        self.outputBytes = outputBytes
    }
}

public struct HostResponse: Codable, Equatable, Sendable {
    public static let protocolVersion = 1

    public var version: Int
    public var error: String?
    public var processIdentifier: Int32?
    /// True when `open` found the process still running and did not start a new one.
    public var reattached: Bool?
    /// Explicit result of `reopen`; absent on older hosts and other operations.
    public var sessionExists: Bool?
    /// `open`/`reopen`: end of the replay that follows the response as one output frame.
    /// `attach`: where the output that follows starts; later than the requested offset when the
    /// host no longer holds the output in between. Older hosts omit it on `attach`.
    public var offset: UInt64?
    public var replayLength: Int?
    public var sessions: [HostSessionInfo]?
    /// Optional extensions preserve existing-only access to hosts speaking protocol v1.
    public var capabilities: [String]?
    public var resources: HostResourceSnapshot?
    public var startTicket: HostStartTicket?
    public var startLimits: HostStartLimits?
    public var hostGeneration: UUID?

    public init(error: String? = nil) {
        version = Self.protocolVersion
        self.error = error
    }
}

public extension HostFrame {
    static func control(_ value: some Encodable) throws -> Self {
        try Self(kind: .control, payload: Array(JSONEncoder().encode(value)))
    }

    func decode<Value: Decodable>(_: Value.Type) throws -> Value {
        try JSONDecoder().decode(Value.self, from: Data(payload))
    }
}
