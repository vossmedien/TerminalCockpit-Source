import Foundation
import MemoryFeature

struct MemoryMCPServer {
    let repository: MemoryPackRepository

    func run() {
        MCPStdio.run(catalog: toolDefinitions()) { handle($0) }
    }
}

private extension MemoryMCPServer {
    func handle(_ request: [String: Any]) {
        guard let method = request["method"] as? String else { return }
        let id = request["id"]
        switch method {
        case "initialize":
            respond(id: id, result: initializeResult())
        case "tools/list":
            respond(id: id, result: ["tools": toolDefinitions()])
        case "tools/call":
            callTool(id: id, request: request)
        case "notifications/initialized", "notifications/cancelled":
            break
        default:
            if id != nil {
                respondError(id: id, code: -32601, message: "Method not found")
            }
        }
    }

    func initializeResult() -> [String: Any] {
        let summary = (try? repository.summary()) ?? nil
        let scope = ProcessInfo.processInfo.environment["TERMINAL_COCKPIT_MEMORY_SCOPE"] ?? "approved"
        let instructions = MemoryServerInstructions.make(scope: scope, summary: summary)
        return [
            "protocolVersion": "2024-11-05",
            "capabilities": ["tools": ["listChanged": true]], // announced after a HelperHandover
            "serverInfo": ["name": "terminal-cockpit-memory", "version": "1.0.0"],
            "instructions": instructions,
        ]
    }

    func callTool(id: Any?, request: [String: Any]) {
        guard let params = request["params"] as? [String: Any],
              let name = params["name"] as? String
        else {
            respondError(id: id, code: -32602, message: "Invalid tool parameters")
            return
        }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        do {
            let result = try toolResult(name: name, arguments: arguments)
            respond(id: id, result: ["content": [["type": "text", "text": result]]])
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "Memory tool failed"
            respond(id: id, result: [
                "content": [["type": "text", "text": message]],
                "isError": true,
            ])
        }
    }

    func toolResult(name: String, arguments: [String: Any]) throws -> String {
        switch name {
        case "memory_registry":
            return try encoded(repository.registry())
        case "memory_search":
            guard let query = arguments["query"] as? String else {
                throw MemoryServerError.missingQuery
            }
            let maximum = arguments["max_results"] as? Int ?? 12
            let offset = arguments["offset"] as? Int ?? 0
            return try encoded(repository.search(query: query, maxResults: maximum, offset: offset))
        case "memory_read":
            guard let path = arguments["path"] as? String else {
                throw MemoryServerError.missingPath
            }
            let startLine = arguments["start_line"] as? Int ?? 1
            let maxLines = arguments["max_lines"] as? Int ?? 120
            return try encoded(repository.read(
                relativePath: path,
                startLine: startLine,
                maxLines: maxLines,
            ))
        default:
            throw MemoryServerError.unknownTool
        }
    }

    func encoded(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let result = try String(bytes: encoder.encode(value), encoding: .utf8) else {
            throw MemoryServerError.encodingFailed
        }
        return result
    }

    func respond(id: Any?, result: Any) {
        MCPStdio.respond(id: id, result: result)
    }

    func respondError(id: Any?, code: Int, message: String) {
        MCPStdio.respondError(id: id, code: code, message: message)
    }
}

private enum MemoryServerError: LocalizedError {
    case missingQuery
    case missingPath
    case unknownTool
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .missingQuery: "Eine Suchanfrage fehlt."
        case .missingPath: "Ein relativer Memory-Pfad fehlt."
        case .unknownTool: "Unbekanntes Memory-Werkzeug."
        case .encodingFailed: "Memory-Daten konnten nicht sicher codiert werden."
        }
    }
}
