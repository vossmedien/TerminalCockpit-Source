import Foundation
import OpenCodeAdapter
import TerminalAPI

/// The two phases of an OpenCode start observation (identity, then goal) with ONE liveness (K2
/// follow-up): the knowledge that the identity phase saw the tile's service running reaches the goal
/// phase, so a stop between or during the phases ends the observation without a goal failure, a failed
/// start or a limit read. A cancelled task (every stop path cancels it) ends it the same way.
@MainActor
struct OpenCodeStartObservationFlow {
    let lookup: TerminalLaunchConfiguration, since: Date, brief: String, goal: String?
    let home: URL, goalStatePath: URL?
    var identityAttempts = 40, pollInterval: TimeInterval = 3, turnInterval: TimeInterval = 5
    var stateInterval: TimeInterval = 2
    var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    func run(
        bind: (OpenCodeSessionIdentity) async -> Void,
        report: (_ failure: String, _ kind: String) async -> Void,
        finished: (_ sessionID: String) async -> Void,
    ) async {
        let (executable, environment, directory) = (lookup.executable, lookup.environment, lookup.workingDirectory)
        var liveness = OpenCodeTileLiveness(executable: executable, environment: environment, directory: directory)
        guard let identity = await OpenCodeStartObservation.identity(
            executable: executable, environment: environment, directory: directory, since: since, brief: brief,
            liveness: &liveness, attempts: identityAttempts, pollInterval: pollInterval, sleep: sleep,
        ) else {
            guard !liveness.hasStopped, !Task.isCancelled else { return }
            let failure = "Die OpenCode-Sitzung wurde nicht beobachtet; der Bericht bleibt ungebunden."
            return await report(failure, "start")
        }
        await bind(identity)
        guard let goal, !Task.isCancelled else { return }
        let outcome = await OpenCodeStartObservation.goal(
            executable: executable, environment: environment, directory: directory, sessionID: identity.sessionID,
            goal: goal, home: home, goalStatePath: goalStatePath, liveness: &liveness,
            turnInterval: turnInterval, stateInterval: stateInterval, sleep: sleep,
        )
        guard outcome != .stopped, !liveness.hasStopped, !Task.isCancelled else { return }
        if let failure = outcome.failure {
            await report(failure, "goal")
        }
        await finished(identity.sessionID)
    }
}
