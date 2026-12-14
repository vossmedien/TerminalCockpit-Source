import CoreDomain
import Foundation

/// The lead's review cost of one handback is the token use of the review, not the lead session's
/// whole cumulative total (review 5, point 14). The baseline is recorded when the handback arrives;
/// the decision notes the difference and moves the baseline, so a second review is measured alone.
@MainActor
enum CockpitLeadReviewCost {
    static let key = "cockpit.lead.review.baseline"

    /// A new handback arrived: everything before it is not part of this review.
    static func reset(for lead: SessionID, tokens: Int?, defaults: UserDefaults = .cockpit) {
        guard let tokens else { return }
        var all = defaults.dictionary(forKey: key) as? [String: Int] ?? [:]
        all[lead.rawValue.uuidString] = tokens
        defaults.set(all, forKey: key)
    }

    /// The tokens this review used; nil when nothing new was measured.
    static func takeDelta(for lead: SessionID, tokens: Int, defaults: UserDefaults = .cockpit) -> Int? {
        var all = defaults.dictionary(forKey: key) as? [String: Int] ?? [:]
        let previous = all[lead.rawValue.uuidString] ?? 0
        all[lead.rawValue.uuidString] = tokens
        defaults.set(all, forKey: key)
        let delta = tokens - previous
        return delta > 0 ? delta : nil
    }
}
