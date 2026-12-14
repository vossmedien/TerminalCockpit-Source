import Foundation

/// Pictures of tracked answers and instructions. The persisted receipt keeps only the picture's
/// digest, so a retry re-attaches the JPEG from here. Ceiling: memory only, so after a relaunch no
/// retry is offered for a picture delivery, and at most `limit` pictures are kept (oldest go first);
/// storing them beside the receipts would lift both.
struct CompanionRetainedPictures {
    static let limit = 8
    private var order: [UUID] = []
    private var pictures: [UUID: Data] = [:]

    mutating func retain(_ jpeg: Data?, for id: UUID) {
        guard let jpeg else { return }
        order.removeAll { $0 == id }
        order.append(id)
        pictures[id] = jpeg
        while order.count > Self.limit {
            pictures[order.removeFirst()] = nil
        }
    }

    func picture(for id: UUID) -> Data? {
        pictures[id]
    }
}

extension CompanionCommands {
    /// The receipt keeps no picture; without the retained one a retry would send the words alone.
    func retriesWholly(_ delivery: TrackedDelivery) -> Bool {
        delivery.command.imageDigest == nil || retainedPictures.picture(for: delivery.id) != nil
    }
}
