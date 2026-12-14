import Foundation

/// Where a delegated worker may start: `local` keeps it on this Mac, `auto` lets the Cockpit place it
/// on a site whose rule allows the work. A request without a placement is `auto`.
public enum DelegationPlacement: String, Codable, CaseIterable, Sendable {
    /// This Mac only: the delegator needs the worker here (Xcode, Computer Use, a local build).
    case local
    /// The Cockpit's placement rule decides; routine work with build stays here or on Inhouse.
    case auto
}

/// Operating mode of a delegated worker (Workflow Modernization 07.12.2026):
/// `single` = Mode B (single worker with commit-enforced owned_files allowlist);
/// `swarmWave` = Mode A (single-provider wave session allowed to run internal parallel worktrees);
/// `acceptance` = a single worker's acceptance, journey or integration order that binds tickets in "Umgesetzt"
/// and those of accepted implementation orders (TC#355, `BoardStartRule.acceptance`).
public enum DelegationExecutionMode: String, Codable, CaseIterable, Sendable {
    case single
    case swarmWave = "swarm_wave"
    case acceptance
}

/// Per-ticket outcome reported by a wave worker in `cockpit_report`.
public struct WaveTicketResult: Codable, Equatable, Sendable {
    public var ticket: Int
    /// `"erfolg"`, `"offen"` or `"blockiert"`.
    public var status: String
    public var evidence: String

    public init(ticket: Int, status: String, evidence: String) {
        self.ticket = ticket
        self.status = status
        self.evidence = evidence
    }
}
