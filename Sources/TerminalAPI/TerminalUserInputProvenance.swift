/// Provenance for the Return currently offered to a submit interceptor. Manual clipboard paste
/// is user input; programmatic session delivery and text merely displayed by the CLI are not.
public struct TerminalUserInputProvenance: Equatable, Sendable {
    public let containsManualPaste: Bool
    public let ownsWholeDraft: Bool

    public init(containsManualPaste: Bool = false, ownsWholeDraft: Bool = false) {
        self.containsManualPaste = containsManualPaste
        self.ownsWholeDraft = ownsWholeDraft
    }
}
