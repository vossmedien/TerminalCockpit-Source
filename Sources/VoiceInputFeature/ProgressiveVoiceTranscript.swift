import Foundation

public struct VoiceTranscriptSegment: Equatable, Sendable {
    public let text: String
    public let startSeconds: Double
    public let endSeconds: Double
    public let isFinal: Bool

    public init(text: String, startSeconds: Double, endSeconds: Double, isFinal: Bool) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = max(startSeconds, endSeconds)
        self.isFinal = isFinal
    }

    func overlaps(_ other: Self) -> Bool {
        startSeconds < other.endSeconds && other.startSeconds < endSeconds
    }
}

public struct ProgressiveVoiceTranscript: Equatable, Sendable {
    private var finalized: [VoiceTranscriptSegment] = []
    private var volatile: VoiceTranscriptSegment?

    public init() {}

    public mutating func ingest(_ segment: VoiceTranscriptSegment) {
        let normalized = VoiceTranscript.normalized(segment.text)
        let normalizedSegment = VoiceTranscriptSegment(
            text: normalized,
            startSeconds: segment.startSeconds,
            endSeconds: segment.endSeconds,
            isFinal: segment.isFinal,
        )
        if normalizedSegment.isFinal {
            ingestFinal(normalizedSegment)
        } else {
            volatile = normalized.isEmpty ? nil : normalizedSegment
        }
    }

    public var text: String {
        VoiceTranscript.mergingOverlapping(
            finalized.map(\.text) + [volatile?.text].compactMap(\.self),
        )
    }

    public mutating func reset() {
        finalized.removeAll(keepingCapacity: true)
        volatile = nil
    }

    private mutating func ingestFinal(_ segment: VoiceTranscriptSegment) {
        guard !segment.text.isEmpty else { return }
        finalized.removeAll { $0.overlaps(segment) }
        finalized.append(segment)
        finalized.sort {
            if $0.startSeconds == $1.startSeconds {
                return $0.endSeconds < $1.endSeconds
            }
            return $0.startSeconds < $1.startSeconds
        }
        if volatile?.overlaps(segment) == true {
            volatile = nil
        }
    }
}
