import CodexAppServerProtocol
import Foundation

extension CodexCapabilityDetector {
    static func serverRequestReport(
        stableSchema: JSONValue, experimentalSchema: JSONValue,
    ) -> CodexServerRequestCapabilityReport {
        let stable: Set<String>
        do { stable = try requestMethods(in: stableSchema, definition: "ServerRequest", allowEmpty: true) }
        catch { return unavailableServerRequests(role: .stable, error: error) }
        let experimental: Set<String>
        do { experimental = try requestMethods(in: experimentalSchema, definition: "ServerRequest", allowEmpty: true) }
        catch { return unavailableServerRequests(role: .experimental, error: error) }
        guard stable.isSubset(of: experimental) else {
            return .init(
                source: .conservativeFallback, stableMethods: [], experimentalMethods: [],
                diagnostic: "capability_schema_experimental_missing_stable_server_methods",
            )
        }
        return .init(
            source: .generatedSchema, stableMethods: stable,
            experimentalMethods: experimental.subtracting(stable),
        )
    }

    private static func unavailableServerRequests(
        role: SchemaRole, error: Error,
    ) -> CodexServerRequestCapabilityReport {
        let fragment = (error as? SchemaParseError)?.diagnosticFragment
            .replacingOccurrences(of: "client_request", with: "server_request") ?? "invalid_server_request"
        return .init(
            source: .conservativeFallback, stableMethods: [], experimentalMethods: [],
            diagnostic: "capability_schema_\(role.rawValue)_\(fragment)",
        )
    }
}
