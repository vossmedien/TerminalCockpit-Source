import Foundation

/// Closed diagnostic vocabulary: no message, proposal, path or error description is emitted.
public enum NativePeerDiagnostic {
    public enum Failure: String, Sendable {
        case notManaged = "ORCH_NOT_MANAGED"
        case permissionChanged = "ORCH_PERMISSION_CHANGED"
        case unavailable = "ORCH_UNAVAILABLE"
        case stale = "ORCH_STALE"
        case quotaRestricted = "ORCH_QUOTA_RESTRICTED"
        case providerRateLimited = "ORCH_PROVIDER_RATE_LIMITED"
        case evaluationTimedOut = "ORCH_EVALUATION_TIMED_OUT"
        case permissionUpdateUnsupported = "ORCH_PERMISSION_UPDATE_UNSUPPORTED"
        case modelUnavailable = "ORCH_MODEL_UNAVAILABLE"
        case invalidAssessment = "ORCH_INVALID_ASSESSMENT"
        case contextWindowExceeded = "ORCH_CONTEXT_WINDOW_EXCEEDED"
        case answeredByUser = "ORCH_ANSWERED_BY_USER"
        case answeredAutomatically = "ORCH_ANSWERED_AUTOMATICALLY"
        case cancelled = "CANCELLED"
        case unclassified = "UNCLASSIFIED"
    }

    public enum Site: String, Sendable {
        case terminalInputGuard = "PEER_TERMINAL_INPUT_GUARD"
        case admissionGuard = "NATIVE_ADMISSION_GUARD"
        case bindingGuard = "NATIVE_BINDING_GUARD"
        case snapshotAwait = "NATIVE_SNAPSHOT_AWAIT"
        case snapshotIdentityGuard = "NATIVE_SNAPSHOT_IDENTITY_GUARD"
        case deliveryAwait = "NATIVE_DELIVERY_AWAIT"
        case authorizationAwait = "NATIVE_AUTHORIZATION_AWAIT"
    }

    public static func code(for error: Error) -> Failure {
        if error is CancellationError {
            return .cancelled
        }
        switch error as? OrchestrationError {
        case .notManaged: return .notManaged
        case .permissionChanged: return .permissionChanged
        case .unavailable: return .unavailable
        case .stale: return .stale
        case let error?: return otherCode(for: error)
        case nil: return .unclassified
        }
    }

    private static func otherCode(for error: OrchestrationError) -> Failure {
        switch error {
        case .quotaRestricted: .quotaRestricted
        case .providerRateLimited: .providerRateLimited
        case .evaluationTimedOut: .evaluationTimedOut
        case .permissionUpdateUnsupported: .permissionUpdateUnsupported
        case .modelUnavailable: .modelUnavailable
        case .invalidAssessment: .invalidAssessment
        case .contextWindowExceeded: .contextWindowExceeded
        case .answeredByUser: .answeredByUser
        case .answeredAutomatically: .answeredAutomatically
        default: .unclassified
        }
    }

    public static func record(_ site: Site, error: Error, actionID: UUID) {
        let code = code(for: error).rawValue
        OrchestrationLog.logger.notice(
            """
            native delivery site=\(site.rawValue, privacy: .public) \
            code=\(code, privacy: .public) action=\(actionID, privacy: .public)
            """,
        )
    }

    /// Observe the existing await without replacing its error or adding a retry/authorization.
    @MainActor
    public static func capture<Value>(
        _ site: Site, actionID: UUID, operation: @MainActor () async throws -> Value,
    ) async rethrows -> Value {
        do { return try await operation() }
        catch {
            record(site, error: error, actionID: actionID)
            throw error
        }
    }
}
