import Foundation

/// Every tool's schema declares `additionalProperties: false`; the server now holds callers to it. Until
/// 16.11.2026 an unknown field was dropped in silence (`cockpit_delegate` with `account_id` started a
/// worker on the default account, `cockpit_session_stop` with `target_session_id` stopped the caller).
enum MCPArgumentValidation {
    struct UnknownFields: LocalizedError, Equatable {
        let tool: String
        let fields: [String]
        let allowed: [String]

        var errorDescription: String? {
            "UNKNOWN_FIELD: \(fields.joined(separator: ", ")) – \(tool) kennt "
                + (fields.count == 1 ? "dieses Feld" : "diese Felder")
                + " nicht; nichts ausgeführt. Erlaubt: \(allowed.joined(separator: ", "))."
        }
    }

    /// Who is calling, not what to do: external agents send their identity to every tool, and tools
    /// that do not need it (`cockpit_sessions`) ignore it; a tool that refuses it still checks itself.
    static let callerContext: Set = ["api_version", "cwd", "external_agent_id", "source_session_id", "source_thread_id"]

    /// Throws for argument names the named tool's schema does not declare. A tool without a closed
    /// schema, or a name the catalog does not know, is left to its own dispatch. A `…_status` read also
    /// takes its request's own fields: callers resend the unchanged request, and a read acts on none.
    static func requireDeclared(_ arguments: [String: Any], tool: String?, catalog: [[String: Any]]) throws {
        guard let tool, let declared = closedProperties(tool, catalog: catalog) else { return }
        var accepted = declared.union(callerContext)
        if tool.hasSuffix("_status"), let request = closedProperties(String(tool.dropLast(7)), catalog: catalog) {
            accepted.formUnion(request)
        }
        let unknown = arguments.keys.filter { !accepted.contains($0) }.sorted()
        guard !unknown.isEmpty else { return }
        throw UnknownFields(tool: tool, fields: unknown, allowed: declared.sorted())
    }

    private static func closedProperties(_ tool: String, catalog: [[String: Any]]) -> Set<String>? {
        guard let schema = catalog.first(where: { $0["name"] as? String == tool })?["inputSchema"]
            as? [String: Any], schema["additionalProperties"] as? Bool == false else { return nil }
        return Set((schema["properties"] as? [String: Any] ?? [:]).keys)
    }
}
