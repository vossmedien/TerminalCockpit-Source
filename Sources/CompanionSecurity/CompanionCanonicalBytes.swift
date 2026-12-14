import Foundation

/// v1 integers are unsigned, network byte order; strings are length-prefixed exact UTF-8.
/// No JSON ordering, locale conversion, Unicode normalization, or implicit separators.
struct CompanionCanonicalWriter {
    private(set) var bytes = Data()

    mutating func integer(_ value: UInt64, width: Int) {
        for shift in stride(from: (width - 1) * 8, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: value >> shift))
        }
    }

    mutating func uuid(_ value: UUID) {
        var raw = value.uuid
        withUnsafeBytes(of: &raw) { bytes.append(contentsOf: $0) }
    }

    mutating func string(_ value: String) {
        let data = Data(value.utf8)
        integer(UInt64(data.count), width: 2)
        bytes.append(data)
    }

    mutating func bytesAppend(_ value: Data) {
        bytes.append(value)
    }
}

struct CompanionCanonicalReader {
    let bytes: Data
    private(set) var offset = 0

    var remaining: Int {
        bytes.count - offset
    }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw CompanionSecurityFailure.malformed }
        let start = bytes.startIndex + offset
        offset += count
        return bytes.subdata(in: start ..< start + count)
    }

    mutating func integer(width: Int) throws -> UInt64 {
        try take(width).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    mutating func uuid() throws -> UUID {
        let raw = try [UInt8](take(16))
        return UUID(uuid: (
            raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
            raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15],
        ))
    }

    mutating func string() throws -> String {
        let count = try Int(integer(width: 2))
        guard count <= 512, let value = try String(data: take(count), encoding: .utf8) else {
            throw CompanionSecurityFailure.malformed
        }
        return value
    }
}
