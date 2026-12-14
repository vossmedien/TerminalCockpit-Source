import Darwin
import Foundation

enum LineAccumulatorError: Error, Equatable, Sendable {
    case frameTooLarge(maximumBytes: Int, observedBytes: Int)
    case incompleteFrame(byteCount: Int)
}

struct LineAccumulatorAppendResult: Equatable, Sendable {
    let lines: [Data]
    let failure: LineAccumulatorError?
}

struct LineAccumulator: Sendable {
    static let defaultMaximumFrameBytes = CodexAppServerClient.defaultMaximumFrameBytes

    let maximumFrameBytes: Int
    private var storage = Data()
    private var frameStartOffset = 0

    init(maximumFrameBytes: Int = Self.defaultMaximumFrameBytes) {
        precondition(maximumFrameBytes > 0 && maximumFrameBytes < Int.max)
        self.maximumFrameBytes = maximumFrameBytes
    }

    var pendingByteCount: Int {
        storage.count - frameStartOffset
    }

    mutating func append(_ data: Data) -> LineAccumulatorAppendResult {
        guard !data.isEmpty else { return LineAccumulatorAppendResult(lines: [], failure: nil) }
        var lines: [Data] = []
        var inputCursor = data.startIndex

        do {
            try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                while inputCursor < data.endIndex {
                    if let newline = Self.newlineIndex(in: bytes, data: data, from: inputCursor) {
                        try appendSegment(data[inputCursor ..< newline], terminatesFrame: true)
                        appendCurrentFrame(to: &lines)
                        inputCursor = data.index(after: newline)
                        compactConsumedBytesIfNeeded()
                    } else {
                        try appendSegment(data[inputCursor...], terminatesFrame: false)
                        inputCursor = data.endIndex
                    }
                }
            }
        } catch let failure as LineAccumulatorError {
            reset()
            return LineAccumulatorAppendResult(lines: lines, failure: failure)
        } catch {
            preconditionFailure("LineAccumulator produced an unexpected error: \(error)")
        }

        compactConsumedBytesIfNeeded()
        return LineAccumulatorAppendResult(lines: lines, failure: nil)
    }

    mutating func finish() throws {
        let incompleteByteCount = pendingByteCount
        reset()
        guard incompleteByteCount == 0 else {
            throw LineAccumulatorError.incompleteFrame(byteCount: incompleteByteCount)
        }
    }
}

private extension LineAccumulator {
    static let carriageReturn: UInt8 = 0x0D
    static let compactionThreshold = 64 * 1024

    static func newlineIndex(in bytes: UnsafeRawBufferPointer, data: Data, from index: Int) -> Int? {
        let offset = index - data.startIndex
        guard let base = bytes.baseAddress,
              let newline = memchr(base.advanced(by: offset), 0x0A, bytes.count - offset)
        else { return nil }
        return data.startIndex + base.distance(to: UnsafeRawPointer(newline))
    }

    mutating func appendSegment(_ segment: Data.SubSequence, terminatesFrame: Bool) throws {
        let combinedByteCount = pendingByteCount + segment.count
        let lastByte = segment.last ?? currentFrameLastByte

        if terminatesFrame {
            let contentByteCount = combinedByteCount - (lastByte == Self.carriageReturn ? 1 : 0)
            guard contentByteCount <= maximumFrameBytes else {
                throw LineAccumulatorError.frameTooLarge(
                    maximumBytes: maximumFrameBytes,
                    observedBytes: contentByteCount,
                )
            }
        } else {
            let permittedPartialByteCount = maximumFrameBytes + (lastByte == Self.carriageReturn ? 1 : 0)
            guard combinedByteCount <= permittedPartialByteCount else {
                throw LineAccumulatorError.frameTooLarge(
                    maximumBytes: maximumFrameBytes,
                    observedBytes: combinedByteCount,
                )
            }
        }

        storage.append(contentsOf: segment)
    }

    var currentFrameLastByte: UInt8? {
        guard pendingByteCount > 0 else { return nil }
        return storage[storage.index(before: storage.endIndex)]
    }

    mutating func appendCurrentFrame(to lines: inout [Data]) {
        var frameEndOffset = storage.count
        if currentFrameLastByte == Self.carriageReturn {
            frameEndOffset -= 1
        }
        if frameEndOffset > frameStartOffset {
            lines.append(Data(storage[frameStartOffset ..< frameEndOffset]))
        }
        frameStartOffset = storage.count
    }

    mutating func compactConsumedBytesIfNeeded() {
        guard frameStartOffset > 0 else { return }
        if frameStartOffset == storage.count {
            storage.removeAll(keepingCapacity: true)
            frameStartOffset = 0
        } else if frameStartOffset >= Self.compactionThreshold {
            storage.removeSubrange(..<frameStartOffset)
            frameStartOffset = 0
        }
    }

    mutating func reset() {
        storage.removeAll(keepingCapacity: false)
        frameStartOffset = 0
    }
}
