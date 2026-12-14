import Foundation

extension MemoryMCPServer {
    func toolDefinitions() -> [[String: Any]] {
        let summary = (try? repository.summary()) ?? nil
        let registryDescription = MemoryServerInstructions.make(
            scope: "approved",
            summary: summary,
        ) + "\nRufe dieses Werkzeug auf, bevor du Detaildateien liest."
        return [registryTool(description: registryDescription), searchTool, readTool]
    }

    private func registryTool(description: String) -> [String: Any] {
        [
            "name": "memory_registry",
            "description": description,
            "inputSchema": objectSchema(properties: [:]),
        ]
    }

    private var searchTool: [String: Any] {
        [
            "name": "memory_search",
            "description": "Sucht on demand nur im explizit freigegebenen Memory-Root. Antwort: matches, "
                + "totalMatches, omittedCount, truncated, budgetExhausted, inspectedFiles. Bei truncated gibt "
                + "es mehr Treffer, als diese Seite zeigt; offset blaettert weiter. budgetExhausted true "
                + "heisst: der Scan endete an seiner Grenze, das Ergebnis kann unvollstaendig sein. Ein Treffer "
                + "kann staleness tragen (stale true: der abgedeckte Code hat sich geaendert).",
            "inputSchema": objectSchema(
                properties: [
                    "query": ["type": "string", "description": "Konkreter Suchbegriff"],
                    "max_results": ["type": "integer", "minimum": 1, "maximum": 24],
                    "offset": [
                        "type": "integer", "minimum": 0,
                        "description": "Treffer ueberspringen; fuer die naechste Seite nutzen",
                    ],
                ],
                required: ["query"],
            ),
        ]
    }

    private var readTool: [String: Any] {
        [
            "name": "memory_read",
            "description": "Liest einen relevanten relativen Pfad innerhalb des freigegebenen Roots. "
                + "Antwort: content, totalLines, truncated, nextStartLine. Ist truncated true, mit "
                + "nextStartLine weiterlesen, statt den Rest zu vermuten. staleness (nur bei Notizen mit covers) "
                + "nennt mit stale true geaenderte Code-Pfade; dann die Notiz im Code verifizieren.",
            "inputSchema": objectSchema(
                properties: [
                    "path": ["type": "string", "description": "Relativer Pfad aus Registry oder Suche"],
                    "start_line": ["type": "integer", "minimum": 1],
                    "max_lines": ["type": "integer", "minimum": 1, "maximum": 200],
                ],
                required: ["path"],
            ),
        ]
    }

    private func objectSchema(
        properties: [String: Any],
        required: [String] = [],
    ) -> [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "additionalProperties": false,
        ]
        if !required.isEmpty {
            schema["required"] = required
        }
        return schema
    }
}
