import CoreDomain

public extension BoardItem {
    static let deliveredLabel = BoardLabel.delivered

    /// Carries `deliveredLabel`, compared without case: GitHub keeps the label as it was typed.
    var isDelivered: Bool {
        labels.contains { $0.lowercased() == Self.deliveredLabel }
    }
}
