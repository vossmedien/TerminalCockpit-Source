import Foundation

/// The agreed shape of a declared external agent identity. It is shared because the app, the helper
/// and the inbox all have to accept exactly the same names.
public enum ExternalAgentIdentity {
    /// A declared agent name: 1–80 ASCII letters, digits, `-` or `_`.
    public static func isValid(_ id: String) -> Bool {
        (1 ... 80).contains(id.count) && id
            .allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}
