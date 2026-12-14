import CoreDomain

/// TC#227: the mark of a worker tile's title. `✗` for a delegation that ended without its result standing: a stop
/// (the stop's end report), the worker's own abort, or its replacement by a successor (whose supersede writes the
/// same abort report, TC#243). `✓` only once the bound ticket reached "Abgenommen" or its predecessor "Erledigt"
/// (TC#216), never because the worker reported; a worker whose ticket another delegation now holds was replaced
/// (`✗`), even when it reported before. `+` otherwise.
enum WorkerTileStatus {
    static func mark(
        column: BoardColumn?, outcome: DelegationOutcome?, replaced: Bool = false,
    ) -> WorkerTileTitle.Mark {
        if outcome == .cancelled || replaced {
            return .discarded
        }
        return column?.isDone == true ? .accepted : .open
    }
}
