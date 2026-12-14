import Foundation

/// Delta builder for one area (PROTOCOL.md: epoch, seq, base). Rows are compared by their encoded JSON.
public struct LeitstandAreaFeed: Sendable {
    public let area: LeitstandArea
    private let makeEpoch: @Sendable () -> String
    private var epoch: String?
    private var seq = 0
    private var encoded: [String: Data] = [:]
    private var order: [String] = []

    public init(area: LeitstandArea, makeEpoch: @escaping @Sendable () -> String = { UUID().uuidString }) {
        self.area = area
        self.makeEpoch = makeEpoch
    }

    /// The next publish is a snapshot with a new epoch.
    public mutating func reset() {
        epoch = nil
        encoded = [:]
        order = []
        seq = 0
    }

    /// Snapshot first (and after `reset`), then deltas; nil when nothing changed.
    public mutating func publish(_ rows: [any LeitstandRow]) -> LeitstandAreaMessage? {
        var unique: [(id: String, json: Data, row: any LeitstandRow)] = []
        var seen: Set<String> = []
        for row in rows where seen.insert(row.id).inserted {
            if let json = LeitstandWire.encode(row) {
                unique.append((row.id, json, row))
            }
        }
        let newOrder = unique.map(\.id)
        guard let epoch else {
            let fresh = makeEpoch()
            epoch = fresh
            seq = 0
            adopt(unique.map { ($0.id, $0.json) }, newOrder)
            return .snapshot(LeitstandSnapshot(area: area, epoch: fresh, seq: 0, rows: unique.map(\.row)))
        }
        let upserted = unique.filter { encoded[$0.id] != $0.json }
        let removed = order.filter { !seen.contains($0) }
        let orderChanged = newOrder != order
        guard !upserted.isEmpty || !removed.isEmpty || orderChanged else { return nil }
        let message = LeitstandDelta(
            area: area, epoch: epoch, base: seq, upserted: upserted.map(\.row), removed: removed,
            order: orderChanged ? newOrder : nil,
        )
        seq += 1
        adopt(unique.map { ($0.id, $0.json) }, newOrder)
        return .delta(message)
    }

    private mutating func adopt(_ pairs: [(String, Data)], _ newOrder: [String]) {
        encoded = Dictionary(uniqueKeysWithValues: pairs)
        order = newOrder
    }
}
