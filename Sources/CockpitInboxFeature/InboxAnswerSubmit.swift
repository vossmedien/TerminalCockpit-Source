import Foundation

public enum InboxAnswerSubmit {
    public enum Step: Equatable, Sendable {
        /// Look at the field again before Return.
        case look
        /// The field holds the words: send Return.
        case submit
        /// Return did not take: send it once more.
        case resubmit
        /// The dialog moved on or closed: the answer is in.
        case taken
        /// The words stand in the field without being taken; nothing more is sent.
        case stranded
    }

    /// Looks at the field before Return gives up (400 ms apart, about 3 s).
    public static let looksBeforeReturn = 8
    /// Return at most twice: the first and one controlled retry.
    public static let maximumReturns = 2

    public static func next(fieldHoldsWords: Bool, dialogOpen: Bool, returnsSent: Int, looks: Int) -> Step {
        guard returnsSent > 0 else {
            if fieldHoldsWords {
                return .submit
            }
            return looks < looksBeforeReturn ? .look : .stranded
        }
        guard dialogOpen, fieldHoldsWords else { return .taken }
        return returnsSent < maximumReturns ? .resubmit : .stranded
    }
}
