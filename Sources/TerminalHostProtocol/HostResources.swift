import Foundation

public enum HostMemoryPressure: String, Codable, Sendable {
    case unknown, normal, warning, critical
}

/// VM figures are separate observations, not additive components of a process footprint.
public struct HostResourceSnapshot: Codable, Equatable, Sendable {
    public var capturedAt: Date
    public var pressureObservedAt: Date?
    public var pressure: HostMemoryPressure
    public var physicalMemoryBytes: UInt64?
    /// Free + inactive pages: reclaimable estimate, not a guaranteed allocation budget.
    public var availableMemoryBytes: UInt64?
    public var compressedBytes: UInt64?
    public var swapUsedBytes: UInt64?

    public init(
        capturedAt: Date, pressureObservedAt: Date?, pressure: HostMemoryPressure,
        physicalMemoryBytes: UInt64? = nil, availableMemoryBytes: UInt64? = nil,
        compressedBytes: UInt64? = nil, swapUsedBytes: UInt64? = nil,
    ) {
        self.capturedAt = capturedAt
        self.pressureObservedAt = pressureObservedAt
        self.pressure = pressure
        self.physicalMemoryBytes = physicalMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
        self.compressedBytes = compressedBytes
        self.swapUsedBytes = swapUsedBytes
    }

    public func isFresh(at now: Date, maximumAge: TimeInterval = 5) -> Bool {
        guard let pressureObservedAt else { return false }
        return (0 ... maximumAge).contains(now.timeIntervalSince(capturedAt))
            && (0 ... maximumAge).contains(now.timeIntervalSince(pressureObservedAt))
    }
}

public enum HostStartIntent: String, Codable, Sendable {
    case manual, automatic
}

/// Keep this identity for the entire original action, including reconnects and cancellation.
public struct HostStartRequest: Codable, Equatable, Sendable {
    public let requestID: UUID
    /// Includes the caller's session/account/runtime generation; never just a process name.
    public let binding: String
    public let intent: HostStartIntent
    public let createdAt: Date

    public init(requestID: UUID = UUID(), binding: String, intent: HostStartIntent, createdAt: Date = Date()) {
        self.requestID = requestID
        self.binding = binding
        self.intent = intent
        self.createdAt = createdAt
    }
}

public struct HostStartTicket: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case waiting, reserved, starting, finished, cancelled, unknown
    }

    public let request: HostStartRequest
    public let hostGeneration: UUID
    public let token: UUID
    public var state: State
    public var reason: String?

    public init(
        request: HostStartRequest, hostGeneration: UUID, token: UUID = UUID(),
        state: State, reason: String? = nil,
    ) {
        self.request = request
        self.hostGeneration = hostGeneration
        self.token = token
        self.state = state
        self.reason = reason
    }
}

/// Conservative startup burst limits, supplemented by native pressure and VM headroom.
public struct HostStartLimits: Codable, Equatable, Sendable {
    public var concurrentStarts: Int
    public var pendingStarts: Int
    public var memoryPerStartBytes: UInt64
    public var memoryReserveBytes: UInt64
    public var reservationSeconds: TimeInterval
    public var startupSettlingSeconds: TimeInterval

    public init(
        concurrentStarts: Int = 2, pendingStarts: Int = 128,
        memoryPerStartBytes: UInt64 = 256 * 1024 * 1024,
        memoryReserveBytes: UInt64 = 512 * 1024 * 1024, reservationSeconds: TimeInterval = 15,
        startupSettlingSeconds: TimeInterval = 2,
    ) {
        self.concurrentStarts = max(1, min(16, concurrentStarts))
        self.pendingStarts = max(1, min(1024, pendingStarts))
        self.memoryPerStartBytes = max(256 * 1024 * 1024, memoryPerStartBytes)
        self.memoryReserveBytes = max(512 * 1024 * 1024, memoryReserveBytes)
        self.reservationSeconds = max(1, min(60, reservationSeconds))
        self.startupSettlingSeconds = max(0.5, min(10, startupSettlingSeconds))
    }
}
