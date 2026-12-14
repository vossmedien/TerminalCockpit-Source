import Foundation

/// Server-initiated requests are separate from methods the client can call.
/// Missing metadata never proves that a native question/approval route is unsupported.
public struct CodexServerRequestCapabilityReport: Codable, Equatable, Sendable {
    public let source: CapabilitySource
    public let stableMethods: Set<String>
    public let experimentalMethods: Set<String>
    public let diagnostic: String?

    public init(
        source: CapabilitySource, stableMethods: Set<String>, experimentalMethods: Set<String>,
        diagnostic: String? = nil,
    ) {
        self.source = source
        self.stableMethods = stableMethods
        self.experimentalMethods = experimentalMethods
        self.diagnostic = diagnostic
    }

    public func availability(of method: String) -> MethodAvailability? {
        guard source == .generatedSchema else { return nil }
        if stableMethods.contains(method) {
            return .stable
        }
        if experimentalMethods.contains(method) {
            return .experimental
        }
        return .unsupported
    }
}
