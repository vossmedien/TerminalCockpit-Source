import CockpitInboxFeature
import CoreDomain
import Foundation

enum CockpitControlGate {
    /// Who the request acts as once admitted.
    enum Admitted: Equatable {
        /// External with a valid proof, or the app itself: the operator's existing path.
        case asOperator
        /// A Cockpit tile; it steers only what its ownership allows.
        case asTile(SessionID)

        var tile: SessionID? {
            if case let .asTile(id) = self {
                id
            } else {
                nil
            }
        }
    }

    /// The user's setting and token as the gate reads them at consumption; tests bind their own.
    struct Credentials: Sendable {
        var externalControlAllowed: @Sendable () -> Bool
        var controlToken: @Sendable () -> String?

        static let live = Self(
            externalControlAllowed: { ExternalAgentControlSetting.isOn },
            controlToken: { ExternalControlToken.current() },
        )
    }

    @TaskLocal static var credentials = Credentials.live

    static func admit(_ request: some ControlledRequest) throws -> Admitted {
        let current = credentials
        let isExternal = if case .external = request.origin {
            true
        } else {
            false
        }
        do {
            // The keychain is read only for an external request: the others need no token.
            try SessionControlAuthority.admit(
                queued: request, externalControlAllowed: isExternal && current.externalControlAllowed(),
                controlToken: isExternal ? current.controlToken() : nil,
            )
        } catch let refusal as SessionControlRefusal {
            throw CockpitControlRefusal(refusal)
        }
        // `admit` refuses every origin a decoder would not accept, so a managed one names a UUID here.
        guard case let .managed(sessionID) = request.origin else { return .asOperator }
        guard let uuid = UUID(uuidString: sessionID) else { throw CockpitControlRefusal(.originMissing) }
        return .asTile(SessionID(rawValue: uuid))
    }

    /// A managed request that names a caller must name the admitted tile itself; without one, that
    /// tile is the caller. The operator keeps the request's own caller (nil: the operator).
    static func caller(_ admitted: Admitted, named reference: String?) throws -> SessionID? {
        let named = try reference.map { value in
            guard let uuid = UUID(uuidString: value) else { throw SessionControlRefusal.foreignTarget }
            return SessionID(rawValue: uuid)
        }
        guard let tile = admitted.tile else { return named }
        guard named == nil || named == tile else { throw SessionControlRefusal.foreignTarget }
        return tile
    }
}

/// A refusal of the gate in the app's words: the code first, then what is missing.
struct CockpitControlRefusal: LocalizedError, Equatable {
    let reason: SessionControlRefusal

    init(_ reason: SessionControlRefusal) {
        self.reason = reason
    }

    /// The code alone, lowercased for receipts that carry a reason word (`launch-hold`).
    var code: String {
        switch reason {
        case .externalNotAllowed: "EXTERNAL_CONTROL_OFF"
        case .controlTokenRequired: "CONTROL_TOKEN_REQUIRED"
        case .originMissing: "ORIGIN_MISSING"
        case .foreignTarget: "FOREIGN_TARGET"
        case .managedCaller: "MANAGED_CALLER"
        case .permissionAnswerForbidden: SessionControlRefusal.permissionAnswerForbiddenCode
        default: "CONTROL_REFUSED"
        }
    }

    var errorDescription: String? {
        switch reason {
        case .externalNotAllowed:
            "EXTERNAL_CONTROL_OFF: „Externe Agenten dürfen Sessions steuern“ ist aus; die wartende "
                + "Steueranfrage wurde nicht ausgeführt."
        case .controlTokenRequired:
            "CONTROL_TOKEN_REQUIRED: Der Nachweis der Anfrage passt nicht zum aktuellen Steuer-Token "
                + "(fehlt, erneuert oder für eine andere Anfrage); nicht ausgeführt."
        case .originMissing:
            "ORIGIN_MISSING: Die Steueranfrage nennt keine gültige Herkunft (altes Format) und gilt nie "
                + "als Operator; nicht ausgeführt."
        default:
            reason.errorDescription
        }
    }
}
