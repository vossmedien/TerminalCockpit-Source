@preconcurrency import AVFoundation
import VoiceInputFeature

extension AppleVoiceInputService {
    func authorize() async throws {
        let microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let microphoneAllowed: Bool = switch microphoneStatus {
        case .authorized:
            true
        case .notDetermined:
            await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            false
        @unknown default:
            false
        }
        guard microphoneAllowed else {
            throw VoiceInputServiceError(.microphoneDenied)
        }
    }
}
