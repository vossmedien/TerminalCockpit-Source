import CockpitInboxFeature
import Foundation
import ReleaseChannelFeature

/// Account-transfer guards describe their actual phase; a process/binding failure is not a missing profile.
struct SessionAccountTransferError: LocalizedError, Equatable, Sendable {
    enum Phase: String, Sendable {
        case sourceValidation = "Quellenprüfung"
        case processInspection = "Prozessprüfung"
        case leadInput = "Lead-Eingabeprüfung"
        case nativeTransfer = "Native Übertragung"
        case targetValidation = "Zielprüfung"
        case targetPersistence = "Zielbindung speichern"
        case leadBinding = "Lead-Zielbindung"
        case targetRestore = "Zielruntime öffnen"
    }

    let phase: Phase
    let detail: String

    init(_ phase: Phase, _ detail: String) {
        self.phase = phase
        self.detail = detail
    }

    var errorDescription: String? {
        "Kontowechsel – \(phase.rawValue): \(detail)"
    }

    /// The target refused before anything was saved or stopped (every `.targetValidation` throw is a
    /// preflight of the stopped path), so another target may be tried. Any other failure, source-side
    /// or with a possible effect, is not retried elsewhere.
    static func isEffectFreeTargetRefusal(_ message: String) -> Bool {
        message.hasPrefix(Self(.targetValidation, "").errorDescription ?? "\u{0}")
    }

    static func nativeTransferFailure(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError, is CockpitScopeStopError, is CockpitGlobalStopPolicyError,
             is SessionInputNotWanted, is RuntimeSwitchPreviewError, is SessionAccountTransferError:
            error
        default:
            Self(.nativeTransfer, error.localizedDescription)
        }
    }
}
