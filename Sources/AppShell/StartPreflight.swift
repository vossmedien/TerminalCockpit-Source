import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import ProjectFeature
import ReleaseChannelFeature

/// One local, read-only look before a manual start: what the checkout looks like, who else runs in
/// the same folder, which instruction sources need attention, how fresh the account usage is, and
/// whether a proven writer already holds this exact session. It never repairs, launches or uploads.
struct StartPreflightInput: Equatable, Sendable {
    struct OtherSession: Identifiable, Equatable, Sendable {
        let id: SessionID
        let name: String
    }

    let sessionID: SessionID
    let sessionName: String
    let path: String
    let otherRunningSessions: [OtherSession]
    let instructionWarnings: [String]
    let usage: StartPreflightUsage
    let writerConflicts: [String]
}

enum StartPreflightUsage: Equatable, Sendable {
    case loading
    case fresh(remainingPercent: Int?, plan: String?)
    case stale(remainingPercent: Int?, plan: String?)
    case unavailable(String)
    case authRequired(String)
    case unknown

    var hasWarning: Bool {
        switch self {
        case .stale, .unavailable, .authRequired: true
        case .loading, .fresh, .unknown: false
        }
    }
}

enum StartPreflightCheckout: Equatable, Sendable {
    case success(CheckoutStatus)
    case failure(String)
}

struct StartPreflightProbeResult: Sendable {
    let pathExists: Bool
    let checkout: StartPreflightCheckout

    static func live(_ path: String) async -> Self {
        let task = Task.detached(priority: .userInitiated) { () -> Self in
            guard LocalDirectoryProbe.exists(at: path) else {
                return Self(
                    pathExists: false,
                    checkout: .failure(String(
                        localized: "Der Projektordner ist nicht erreichbar.",
                        bundle: .main,
                    )),
                )
            }
            guard let status = CheckoutStatusProbe.status(of: path, timeout: 2.5) else {
                return Self(
                    pathExists: true,
                    checkout: .failure(String(
                        localized: "Der Git-Status konnte nicht gelesen werden.",
                        bundle: .main,
                    )),
                )
            }
            return Self(pathExists: true, checkout: .success(status))
        }
        return await task.value
    }
}

struct StartPreflightReport: Equatable, Sendable {
    let sessionName: String
    let path: String
    let pathExists: Bool
    let branch: String?
    let changedFiles: [String]
    let checkoutError: String?
    let otherRunningSessions: [StartPreflightInput.OtherSession]
    let instructionWarnings: [String]
    let usage: StartPreflightUsage
    let writerConflicts: [String]
    let checkedAt: Date

    init(
        input: StartPreflightInput,
        pathExists: Bool,
        checkout: StartPreflightCheckout,
        checkedAt: Date,
    ) {
        sessionName = input.sessionName
        path = input.path
        self.pathExists = pathExists
        switch checkout {
        case let .success(status):
            branch = status.branch
            changedFiles = status.changedFiles
            checkoutError = nil
        case let .failure(message):
            branch = nil
            changedFiles = []
            checkoutError = message
        }
        otherRunningSessions = input.otherRunningSessions
        instructionWarnings = input.instructionWarnings
        usage = input.usage
        writerConflicts = input.writerConflicts
        self.checkedAt = checkedAt
    }

    /// Dirty files, another running terminal in the same folder and stale instructions are useful
    /// warnings, but none of them proves that a start would collide with a writer.
    var hasWarnings: Bool {
        !pathExists || checkoutError != nil || !changedFiles.isEmpty
            || !otherRunningSessions.isEmpty || !instructionWarnings.isEmpty
            || usage.hasWarning || !writerConflicts.isEmpty
    }

    /// Only a proven writer for this exact session asks for an explicit acknowledgement.
    var requiresAcknowledgement: Bool {
        !writerConflicts.isEmpty
    }
}

@MainActor
@Observable
final class StartPreflightModel {
    enum Phase: Equatable {
        case loading
        case ready(StartPreflightReport)
    }

    private(set) var phase = Phase.loading
    let input: StartPreflightInput
    @ObservationIgnored private let probe: @Sendable (String) async -> StartPreflightProbeResult

    init(
        input: StartPreflightInput,
        probe: @escaping @Sendable (String) async -> StartPreflightProbeResult = StartPreflightProbeResult.live,
    ) {
        self.input = input
        self.probe = probe
    }

    func load() async {
        phase = .loading
        let result = await probe(input.path)
        guard !Task.isCancelled else { return }
        phase = .ready(StartPreflightReport(
            input: input,
            pathExists: result.pathExists,
            checkout: result.checkout,
            checkedAt: Date(),
        ))
    }
}
