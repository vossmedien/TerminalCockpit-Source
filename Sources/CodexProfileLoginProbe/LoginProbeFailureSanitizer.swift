import CodexRuntime
import Foundation

enum LoginProbeFailureSanitizer {
    static func code(for error: Error) -> String {
        if error is CancellationError {
            return "cancelled"
        }
        if error is CodexPrivateReportDestinationError {
            return "report_destination_failed"
        }
        guard let error = error as? LoginProbeError else {
            return "runtime_failure"
        }
        return typedCode(for: error)
    }

    private static func typedCode(for error: LoginProbeError) -> String {
        switch error {
        case .duplicateFlag, .invalidTimeout, .missingValue, .nonAbsolutePath, .unknownFlag, .unsafePathOverlap:
            "configuration_invalid"
        case .profileIdentityChanged:
            "profile_identity_changed"
        case .profileNotFresh, .preauthenticatedProfile, .preexistingCredentials:
            "profile_not_fresh"
        case .processNotReaped:
            "process_cleanup_failed"
        case .invalidLoginChallenge, .loginCompletionMismatch:
            "login_challenge_invalid"
        case .loginFailed:
            "login_failed"
        case .timedOut:
            "login_timed_out"
        case .accountMissing, .accountTypeMissing:
            "account_validation_failed"
        case .evidenceValidationFailed:
            "evidence_validation_failed"
        default:
            runtimeCode(for: error)
        }
    }

    private static func runtimeCode(for error: LoginProbeError) -> String {
        switch error {
        case .appServerUnavailable, .missingExecutableIdentity, .unexpectedCLIVersion:
            "runtime_trust_failed"
        case .capabilityContractUnavailable:
            "capability_contract_unavailable"
        default:
            "runtime_failure"
        }
    }
}
