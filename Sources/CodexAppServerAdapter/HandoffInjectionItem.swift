import CodexAPI
import CodexAppServerProtocol
import Foundation

enum HandoffInjectionItem {
    static func make(_ envelope: CodexHandoffEnvelope) -> JSONValue {
        .object([
            "type": .string("message"),
            "role": .string("user"),
            "content": .array([
                .object([
                    "type": .string("input_text"),
                    "text": .string(render(envelope)),
                ]),
            ]),
        ])
    }

    static func render(_ envelope: CodexHandoffEnvelope) -> String {
        var sections = [
            String(localized: "# Session-Übergabe", bundle: .main),
            String(
                localized: "Dieser Thread übernimmt den Arbeitsstand aus \(envelope.sourceSessionName) ",
                bundle: .main,
            )
                + String(localized: "(Account: \(envelope.sourceAccountName)) fort.", bundle: .main),
        ]
        if let goal = envelope.context.goal {
            sections += [String(localized: "## Ziel", bundle: .main), goal]
        }
        if let plan = envelope.context.lastPlan {
            sections += [String(localized: "## Letzter Plan", bundle: .main), plan]
        }
        if !envelope.context.visibleHistory.isEmpty {
            sections += [String(localized: "## Begrenzte sichtbare Historie", bundle: .main)]
            sections += envelope.context.visibleHistory.map { message in
                "[\(message.role == .user ? "User" : "Assistant")] \(message.text)"
            }
        }
        if envelope.context.omittedMessageCount > 0 {
            sections.append(String(
                localized: "\(envelope.context.omittedMessageCount) ältere sichtbare Nachrichten wurden ausgelassen.",
                bundle: .main,
            ))
        }
        sections.append(String(
            localized: "Prüfe Projektzustand und Dateien, bevor du die Arbeit fortsetzt.",
            bundle: .main,
        ))
        return sections.joined(separator: "\n\n")
    }
}
