import CoreDomain

public extension BoardItem {
    /// The label a lead sets once the source acceptance is done (TC#277); the ticket then waits only for its journey.
    static let deliveredLabel = BoardLabel.delivered

    /// Carries `deliveredLabel`, compared without case: GitHub keeps the label as it was typed.
    var isDelivered: Bool {
        labels.contains { $0.lowercased() == Self.deliveredLabel }
    }
}
