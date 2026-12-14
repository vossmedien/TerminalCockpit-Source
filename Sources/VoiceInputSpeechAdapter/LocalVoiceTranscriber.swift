import Foundation

struct LocalVoiceTranscriptionRequest: Sendable {
    let samples: [Float]
    let localeIdentifier: String
    let vocabulary: [String]
}

protocol LocalVoiceTranscribing: AnyObject, Sendable {
    func transcribe(_ request: LocalVoiceTranscriptionRequest) async throws -> String
}

enum LocalVoiceTranscriptionError: Error, Sendable {
    case insufficientAudio
    case emptyTranscript
    case untrustedModel
}
