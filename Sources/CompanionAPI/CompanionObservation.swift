import Foundation

/// Whether the Mac could read the native source that backs a displayed status. The companion must
/// never turn an unavailable App-Server read into an idle, completed or answered state.
public struct CompanionObservation: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// The Mac read the complete source needed for this presentation.
        case current
        /// The Mac has a bounded window only; omitted history or items remain unknown.
        case partial
        /// The native source could not be read. Existing mirrored content is retained as history.
        case unavailable
    }

    public static let maximumDetailLength = 400

    public let state: State
    /// A concise, user-readable reason such as a bounded App-Server frame rejection. Never a raw
    /// transcript or tool payload.
    public let detail: String?

    public init(state: State, detail: String? = nil) {
        self.state = state
        let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.detail = trimmed.flatMap { value in
            guard !value.isEmpty else { return nil }
            return value.count <= Self.maximumDetailLength ? value : String(value.prefix(Self.maximumDetailLength))
        }
    }
}
