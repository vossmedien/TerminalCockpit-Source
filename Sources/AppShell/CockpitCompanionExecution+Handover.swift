import CompanionAPI
import CompanionSecurity
import Foundation

/// The device grant an iPhone instruction was admitted under, kept durably so a copy that follows a
/// new project lead is still checked against the device after the live permit is gone (a restart, or
/// the hand-over itself releasing it). It names the pair, the request and the level the instruction
/// needed; `revocation` holds the reason once a revocation was seen, and it survives restarts.
struct CompanionDeviceGrantReference: Codable, Equatable {
    let commandID: UUID
    let pairID: UUID
    let epoch: UInt64
    let senderID: UUID
    let recipientID: UUID
    let payloadDigest: Data
    let authorityGeneration: UInt64
    let requiredLevel: CompanionAccessLevel
    let admittedAt: Date
    var revocation: String?
    /// The Mac has said once, visibly, that this copy was not typed.
    var announced = false

    /// The exact authentication the pair registry is asked about again before the copy is typed.
    var authentication: CompanionPayloadAuthentication? {
        try? .init(
            pairID: pairID, epoch: epoch, senderID: senderID, recipientID: recipientID, requestID: commandID,
            payloadDigest: payloadDigest, authorityGeneration: authorityGeneration,
        )
    }
}

/// What the device side says now, read from durable state only: the pair registry (through
/// `authorize`), the stored access level and the global STOP latch. None of it is lost by a restart.
struct CompanionDeviceFacts {
    let level: CompanionAccessLevel
    let isPairing: Bool
    let isStopped: Bool
    /// The STOP latch could not be read: neither a stop by the user nor proof that there was none.
    var stopUnclear = false
    let authorize: (CompanionPayloadAuthentication) throws -> Void

    @MainActor static var live: Self {
        let companion = CockpitCompanion.shared
        let security = companion.security
        let stop = CockpitGlobalStopPolicy.shared
        let stopUnclear = stop.persistenceErrorType != nil
        return .init(
            level: companion.level, isPairing: companion.isPairing,
            isStopped: stop.isStopped && !stopUnclear, stopUnclear: stopUnclear,
            authorize: { authentication in
                guard let security else { throw CompanionPairingFailure.pairingRequired }
                try security.authorize(authentication)
            },
        )
    }
}

enum CompanionDeviceGrantStanding: Equatable {
    case holds
    /// The device withdrew it: the copy is never typed.
    case revoked(String)
    /// The pair store could not be read right now; the copy waits, it is neither typed nor dropped.
    case unclear
}

extension CompanionDeviceGrantReference {
    /// A recorded revocation is final. Otherwise the durable facts decide: a revoked or replaced pair,
    /// a level below the one the instruction needed, a running re-pairing or a global STOP revoke.
    func standing(_ facts: CompanionDeviceFacts) -> CompanionDeviceGrantStanding {
        if let revocation {
            return .revoked(revocation)
        }
        if facts.stopUnclear {
            return .unclear
        }
        if facts.isStopped || facts.isPairing {
            return .revoked(Self.stoppedRefusal)
        }
        if facts.level < requiredLevel {
            return .revoked(Self.levelRefusal)
        }
        guard let authentication else { return .revoked(Self.pairRefusal) }
        do {
            try facts.authorize(authentication)
        } catch {
            return CompanionPairingRecheck.meansNotPaired(error) ? .revoked(Self.pairRefusal) : .unclear
        }
        return .holds
    }

    static var pairRefusal: String {
        String(
            // swiftlint:disable:next line_length
            localized: "Die Gerätefreigabe wurde widerrufen oder das iPhone entkoppelt; die Nachricht wurde nicht eingegeben.",
            bundle: .main,
        )
    }

    static var levelRefusal: String {
        String(
            localized: "Die Companion-Stufe wurde unter „Steuern“ gesenkt; die Nachricht wurde nicht eingegeben.",
            bundle: .main,
        )
    }

    static var stoppedRefusal: String {
        String(
            localized: "Das Gerät oder das Cockpit wurde gestoppt; die Nachricht vom iPhone wurde nicht eingegeben.",
            bundle: .main,
        )
    }

    /// A device copy whose grant was never recorded (taken over before this check existed) has no
    /// proof left and is not typed.
    static var missingRefusal: String {
        String(
            localized: "Die Gerätefreigabe ist nicht mehr belegbar; die Nachricht wurde nicht eingegeben.",
            bundle: .main,
        )
    }
}

extension CockpitCompanionExecution {
    /// The durable reference of this admitted permit; nil without a request ID or authority generation.
    func deviceGrantReference(now: Date = Date()) -> CompanionDeviceGrantReference? {
        let authentication = permit.authentication
        guard let commandID = authentication.requestID,
              let generation = authentication.authorityGeneration else { return nil }
        return .init(
            commandID: commandID, pairID: authentication.pairID, epoch: authentication.epoch,
            senderID: authentication.senderID, recipientID: authentication.recipientID,
            payloadDigest: authentication.payloadDigest, authorityGeneration: generation,
            requiredLevel: max(requiredLevel, .steer), admittedAt: now,
        )
    }
}
