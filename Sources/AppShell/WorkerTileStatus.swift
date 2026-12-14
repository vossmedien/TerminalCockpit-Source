import CoreDomain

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
