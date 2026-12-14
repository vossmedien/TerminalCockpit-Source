import CoreDomain

extension WorkerBrief {
    static func executionModeLine(for contract: DelegationContract) -> String {
        if contract.executionMode == .swarmWave {
            return "Betriebsmodus: swarm_wave (Modus A) — interne Parallelisierung in isolierten Worktrees erlaubt; "
                + "konsolidiere alle Änderungen auf deinen Branch und liefere 1 cockpit_report mit "
                + "ticket_results je Einzelticket."
        }
        return "Allowlist-Sperre aktiv (Modus B): "
            + "Pre-Commit/check:diff prüft cockpit-allowlist.json bereits beim Commit."
    }
}
