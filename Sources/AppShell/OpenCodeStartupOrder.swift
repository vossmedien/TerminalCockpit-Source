import Foundation

/// The startup order of the OpenCode orphan sweep. Only the primary window sweeps once, and this call
/// returns only after the sweep finished — every later step of that bootstrap, including the resume of
/// running sessions, therefore starts behind it. The sweep itself is bounded (`OpenCodeOrphanedServices`),
/// so a hanging probe cannot hold the window start.
///
/// Extracted from the view so the rule is testable: a further window never sweeps, because services a
/// sibling window's tiles start must stay.
enum OpenCodeStartupOrder {
    static func sweep(
        isPrimaryWindow: Bool, _ sweep: @Sendable () async -> Void,
    ) async {
        guard isPrimaryWindow else { return }
        await sweep()
    }
}
