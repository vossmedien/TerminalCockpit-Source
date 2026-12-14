import CoreDomain
import Foundation

/// How often Jev's verdicts matched what happened, per day and over the kept week. Only verdicts
/// with a comparison count; unchecked ones say nothing about agreement.
struct JevAgreement {
    struct Point: Identifiable {
        let day: Date
        let rate: Double
        var id: Date {
            day
        }
    }

    let points: [Point]
    let rate: Double?
    let compared: Int

    init(records: [DecisionRecord], calendar: Calendar = .current) {
        var hits: [Date: (agree: Int, total: Int)] = [:]
        for record in records {
            let comparison = JevComparison(record)
            guard comparison != .pending else { continue }
            let day = calendar.startOfDay(for: record.at)
            let current = hits[day] ?? (0, 0)
            hits[day] = (current.agree + (comparison == .agrees ? 1 : 0), current.total + 1)
        }
        points = hits.keys.sorted().map { day in
            let value = hits[day] ?? (0, 1)
            return Point(day: day, rate: Double(value.agree) / Double(max(value.total, 1)))
        }
        let total = hits.values.reduce(0) { $0 + $1.total }
        compared = total
        rate = total == 0 ? nil : Double(hits.values.reduce(0) { $0 + $1.agree }) / Double(total)
    }
}
