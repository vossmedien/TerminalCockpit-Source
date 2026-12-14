import Foundation

/// Historical attention never grants reply authority. New live items carry exact call/index
/// identity and a bound connection generation; the dispatcher also fences the native expected turn.
public enum CodexAsyncQuestionObservationPolicy {
    public static func liveQuestion(
        occurrenceID: String, threadID: String, snapshot: CodexNativeWaitingSnapshot,
        now: Date, maximumAge: TimeInterval,
    ) -> CodexAsyncQuestionOccurrence? {
        guard isFresh(snapshot, threadID: threadID, now: now, maximumAge: maximumAge),
              snapshot.liveAsyncConnectionID?.isEmpty == false,
              !snapshot.resolvedAsyncOccurrenceIDs.contains(occurrenceID),
              !snapshot.closedLiveAsyncOccurrenceIDs.contains(occurrenceID) else { return nil }
        return snapshot.liveAsyncQuestions.first { $0.threadID == threadID && $0.occurrenceID == occurrenceID }
    }

    public enum ReviewState: Equatable, Sendable {
        /// Neither date/text nor native role=user attests a human's own accepted input.
        /// The current snapshot cannot supply superseded-attention authority.
        case unknown
        /// An exact native reply reference was observed; this is not accepted-answer authority.
        case exactReplyReferenceObserved
    }

    public enum ReplyEvidence: Equatable, Sendable {
        case unverified
        case resolved
    }

    public static func reviewState(
        for occurrence: CodexAsyncQuestionOccurrence, snapshot: CodexNativeWaitingSnapshot,
        now: Date, maximumAge: TimeInterval,
    ) -> ReviewState? {
        guard isFresh(snapshot, threadID: occurrence.threadID, now: now, maximumAge: maximumAge),
              snapshot.observedAsyncQuestions.contains(occurrence) else { return nil }
        if snapshot.resolvedAsyncOccurrenceIDs.contains(occurrence.occurrenceID),
           !snapshot.pendingAsyncQuestions.contains(where: { $0.occurrenceID == occurrence.occurrenceID }) {
            return .exactReplyReferenceObserved
        }
        // No origin/provenance is carried by recentUserInputs. Do not inspect their text,
        // prefixes or timing to manufacture own-input attestation or attention retirement.
        return .unknown
    }

    /// Only the existing exact native-resolution projection supplies negative reply evidence.
    /// Neither a blocking waiting flag nor a freshly read async rollout is positive authority.
    public static func replyEvidence(
        occurrenceID: String, threadID: String, snapshot: CodexNativeWaitingSnapshot,
        now: Date, maximumAge: TimeInterval,
    ) -> ReplyEvidence {
        guard isFresh(snapshot, threadID: threadID, now: now, maximumAge: maximumAge),
              snapshot.resolvedAsyncOccurrenceIDs.contains(occurrenceID),
              !snapshot.pendingAsyncQuestions.contains(where: { $0.occurrenceID == occurrenceID })
        else { return .unverified }
        return .resolved
    }

    private static func isFresh(
        _ snapshot: CodexNativeWaitingSnapshot, threadID: String, now: Date, maximumAge: TimeInterval,
    ) -> Bool {
        let age = now.timeIntervalSince(snapshot.capturedAt)
        return snapshot.threadID == threadID && age.isFinite && maximumAge.isFinite
            && maximumAge >= 0 && age >= 0 && age <= maximumAge
    }

    /// Parse the original complete native row's date, without normalizing malformed dates or
    /// manufacturing a Date() fallback. No user text participates in attention identity.
    public static func issuedAt(_ timestamp: String?) -> Date? {
        guard let timestamp, timestamp.utf8.count <= 64,
              timestamp.range(
                  of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$"#,
                  options: .regularExpression,
              ) == timestamp.startIndex ..< timestamp.endIndex,
              let zone = timeZone(timestamp) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = timestamp.contains(".")
            ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        guard let date = formatter.date(from: timestamp), date.timeIntervalSince1970.isFinite else { return nil }
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        let actual = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let expected = timestamp.prefix(19).split(whereSeparator: { "-T:".contains($0) }).compactMap { Int($0) }
        guard expected == [actual.year, actual.month, actual.day, actual.hour, actual.minute, actual.second]
            .compactMap(\.self) else { return nil }
        return date
    }

    private static func timeZone(_ timestamp: String) -> TimeZone? {
        if timestamp.hasSuffix("Z") {
            return TimeZone(secondsFromGMT: 0)
        }
        let suffix = String(timestamp.suffix(6))
        let parts = suffix.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, parts[0] < 24, parts[1] < 60 else { return nil }
        let seconds = (parts[0] * 3600 + parts[1] * 60) * (suffix.hasPrefix("-") ? -1 : 1)
        return TimeZone(secondsFromGMT: seconds)
    }
}
