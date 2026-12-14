import Foundation

/// One unit on the host socket: a kind byte, a big-endian length and the payload.
public struct HostFrame: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        /// A JSON `HostRequest` or `HostResponse`.
        case control = 1
        /// Terminal output, host to attach client.
        case output = 2
        /// Keyboard input, attach client to host.
        case input = 3
        /// Eight bytes: columns and rows as big-endian `UInt32`.
        case resize = 4
        /// Four bytes: the raw wait status of the ended process.
        case exit = 5
    }

    public static let headerSize = 5
    public static let maximumPayload = 8 * 1024 * 1024

    public let kind: Kind
    public let payload: [UInt8]

    public init(kind: Kind, payload: [UInt8]) {
        self.kind = kind
        self.payload = payload
    }

    public var encoded: [UInt8] {
        var bytes = [kind.rawValue]
        bytes.reserveCapacity(Self.headerSize + payload.count)
        let length = UInt32(payload.count)
        bytes += [
            UInt8(length >> 24 & 0xFF),
            UInt8(length >> 16 & 0xFF),
            UInt8(length >> 8 & 0xFF),
            UInt8(length & 0xFF),
        ]
        bytes += payload
        return bytes
    }

    public static func resize(columns: Int, rows: Int) -> Self {
        Self(kind: .resize, payload: bigEndian(UInt32(clamping: columns)) + bigEndian(UInt32(clamping: rows)))
    }

    public static func exit(status: Int32) -> Self {
        Self(kind: .exit, payload: bigEndian(UInt32(bitPattern: status)))
    }

    /// Columns and rows of a `.resize` frame.
    public var size: (columns: Int, rows: Int)? {
        guard kind == .resize, payload.count == 8 else { return nil }
        return (Int(Self.uint32(payload, at: 0)), Int(Self.uint32(payload, at: 4)))
    }

    /// Wait status of an `.exit` frame.
    public var exitStatus: Int32? {
        guard kind == .exit, payload.count == 4 else { return nil }
        return Int32(bitPattern: Self.uint32(payload, at: 0))
    }

    static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    static func uint32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (0 ..< 4).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[offset + $1]) }
    }
}

public enum HostFrameError: Error, Equatable {
    case unknownKind(UInt8)
    case payloadTooLarge(Int)
}

/// Collects bytes from a stream and cuts them into frames.
public struct HostFrameDecoder: Sendable {
    private var buffer: [UInt8] = []
    private var start = 0

    public init() {}

    public mutating func append(_ bytes: some Sequence<UInt8>) {
        buffer.append(contentsOf: bytes)
    }

    /// The next complete frame, nil while more bytes are needed.
    public mutating func next() throws -> HostFrame? {
        guard buffer.count - start >= HostFrame.headerSize else { return nil }
        guard let kind = HostFrame.Kind(rawValue: buffer[start]) else {
            throw HostFrameError.unknownKind(buffer[start])
        }
        let length = Int(HostFrame.uint32(buffer, at: start + 1))
        guard length <= HostFrame.maximumPayload else { throw HostFrameError.payloadTooLarge(length) }
        let end = start + HostFrame.headerSize + length
        guard buffer.count >= end else { return nil }
        let frame = HostFrame(kind: kind, payload: Array(buffer[(start + HostFrame.headerSize) ..< end]))
        start = end
        if start > 64 * 1024 || start == buffer.count {
            buffer.removeFirst(start)
            start = 0
        }
        return frame
    }
}
