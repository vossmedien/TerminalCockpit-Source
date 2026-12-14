/// Optional engine capability for inserting a draft while new work is restricted.
@MainActor
public protocol TerminalDraftPasting: AnyObject {
    /// Preserves the complete text without submission or manual-paste provenance.
    /// Returns false without writing or editing anything when the native paste mode is unsafe.
    func pasteDraftUnderWorkRestriction(_ text: String) throws -> Bool
    func setDraftPasteFeedbackHandler(_ handler: (@MainActor (String?) -> Void)?)
}

public extension TerminalDraftPasting {
    func setDraftPasteFeedbackHandler(_: (@MainActor (String?) -> Void)?) {}
}

/// Payload safety shared by held clipboard paste and the optional engine capability.
public enum TerminalDraftPastePolicy {
    public static func allows(_ text: String, bracketedPaste: Bool) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 9: true
            case 10, 13: bracketedPaste
            case 0 ... 31, 127 ... 159: false
            default: true
            }
        }
    }
}
