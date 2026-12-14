import CockpitInboxFeature
import Foundation

/// `cockpit_wait_for` (`docs/adr/0068-cockpit-wait-for.md`): a durable wait with a deadline instead of
/// polling a status tool. One tool for register and cancel keeps the catalog inside its budget.
enum WaitForToolDefinitions {
    static let name = "cockpit_wait_for"

    static var tool: [String: Any] {
        [
            "name": name,
            "description": """
            Wartet statt Polling: dauerhafte Wartebedingung mit Frist. Weckt diese Session genau einmal mit \
            „[Cockpit · wait_for] …“, wenn sie erfüllt ist oder die Frist abläuft; danach Turn beenden. \
            kind delegation: target = delegation_id erreicht reported, forwarded, declined, ended oder unknown. \
            release_candidate: Kandidat target (Label) geliefert, verworfen oder ersetzt. note: Notiz an \
            Session target zugestellt (weckt selbst). Fremdes oder unbekanntes Ziel: UNKNOWN_TARGET; schon \
            erfüllt: SATISFIED_NOW. Übersteht App-Neustart. cancel = wait_id beendet sie.
            """,
            "inputSchema": DelegationToolDefinitions.schema(
                properties: [
                    "cwd": ["type": "string", "description": "Dein absolutes Arbeitsverzeichnis"],
                    "kind": ["type": "string", "enum": WaitCondition.Kind.allCases.map(\.rawValue)],
                    "target": [
                        "type": "string", "minLength": 1, "maxLength": 200,
                        "description": "delegation_id, Kandidaten-Label oder Session-ID/-Name aus cockpit_sessions",
                    ],
                    "timeout_minutes": [
                        "type": "integer", "minimum": WaitCondition.minimumTimeoutMinutes,
                        "maximum": WaitCondition.maximumTimeoutMinutes,
                        "description": "Frist in Minuten, Pflicht außer bei cancel",
                    ],
                    "request_id": [
                        "type": "string", "format": "uuid",
                        "description": "Optional; gleiche ID, gleiche Wartebedingung",
                    ],
                    "cancel": [
                        "type": "string", "pattern": "^w-[0-9a-f]{8}$",
                        "description": "wait_id einer eigenen offenen Wartebedingung, die endet",
                    ],
                ],
                required: ["cwd"],
            ),
        ]
    }
}
