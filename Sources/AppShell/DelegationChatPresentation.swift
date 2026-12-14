import Foundation

/// Presentation of the Cockpit's existing report format. The original is always kept intact.
struct DelegationChatPresentation {
    let provider: String
    let outcome: String
    let nextStep: String?
    let excerpt: String
    let original: String

    init?(_ text: String) {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first,
              let expression = try? NSRegularExpression(
                  pattern: #"^\[Cockpit\] Ergebnis der Delegation .+ \(([^()]+)\): (.+)$"#,
              ),
              let match = expression.firstMatch(in: first, range: NSRange(first.startIndex..., in: first)),
              let providerRange = Range(match.range(at: 1), in: first),
              let outcomeRange = Range(match.range(at: 2), in: first) else { return nil }
        provider = String(first[providerRange])
        outcome = String(first[outcomeRange])
        original = text
        // The worker's own next step sits inside its fenced report, the Cockpit's default outside.
        let reported = lines.first { $0.hasPrefix(Self.workerNextStep) }
            .map { String($0.dropFirst(Self.workerNextStep.count)) }
        nextStep = reported ?? lines.dropFirst().first(where: { $0.hasPrefix("Nächster Schritt: ") })
            .map { String($0.dropFirst("Nächster Schritt: ".count)) }
        let body = lines.dropFirst().filter { line in
            !["Pfad: ", "Nächster Schritt", "Rückgabe des Workers. ", "<cockpit-relay ", "</cockpit-relay "]
                .contains { line.hasPrefix($0) }
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        excerpt = body.count > 450 ? String(body.prefix(450)) + " …" : body
    }

    static let workerNextStep = "Nächster Schritt laut Worker: "
}
