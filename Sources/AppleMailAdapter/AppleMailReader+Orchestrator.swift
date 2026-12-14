import Foundation
import MailboxFeature

public extension AppleMailReader {
    /// Uses one runner invocation, whose eight-second deadline includes enumeration and excerpts.
    func readForOrchestrator(_ query: OrchestratorMailQuery) async throws -> String {
        // Revalidate even decoded requests at the adapter trust boundary.
        let validated = try OrchestratorMailQuery(
            account: query.account, mailbox: query.mailbox, sender: query.sender, subject: query.subject,
            receivedAfter: query.receivedAfter, receivedBefore: query.receivedBefore, limit: query.limit,
        )
        let data = try await runner.run(
            script: AppleMailOrchestratorScript.read,
            arguments: [JSONEncoder().encode(validated)],
        )
        guard let result = try? JSONDecoder().decode(OrchestratorMailResponse.self, from: data)
        else { throw MailboxReadError.malformedResponse }
        let unavailableAccounts = result.unavailableAccounts ?? []
        let validUnavailableAccounts = unavailableAccounts.allSatisfy { account in
            OrchestratorMailQuery.allowedAccounts.contains(account)
                && (validated.account == nil || account == validated.account)
        }
        guard result.messages.count <= validated.limit,
              result.messages.allSatisfy({
                  OrchestratorMailQuery.allowedAccounts.contains($0.account)
                      && (validated.account == nil || $0.account == validated.account)
                      && $0.excerpt.count <= validated.excerptCharacters
                      && $0.receivedAt.count <= 40 && $0.sender.count <= 1000 && $0.subject.count <= 1000 && $0.mailbox
                      .count <= 1000
              }),
              Set(unavailableAccounts).count == unavailableAccounts.count,
              validUnavailableAccounts,
              unavailableAccounts.isEmpty || result.partial
        else { throw MailboxReadError.malformedResponse }
        return OrchestratorMailReceipt.render(result)
    }
}

private struct OrchestratorMailResponse: Decodable {
    let messages: [OrchestratorMailRow]
    let partial: Bool
    let unavailableAccounts: [String]?
}

private struct OrchestratorMailRow: Decodable {
    let account: String
    let mailbox: String
    let sender: String
    let subject: String
    let receivedAt: String
    let excerpt: String
}

private enum OrchestratorMailReceipt {
    // Receipts are persisted in coordinator chat, whose cap is 4,000 characters. Reserve room
    // below that cap so the domain model never silently clips a Mail result.
    static let maximumCharacters = 3800
    private static let maximumRowCharacters = 1200
    private static let omissionReserve = 120

    static func render(_ result: OrchestratorMailResponse) -> String {
        let unavailableAccounts = result.unavailableAccounts ?? []
        var sections = [String(localized: "Mails lesen: \(result.messages.count) Treffer.", bundle: .main)]
        if result.partial {
            sections.append(String(
                localized: "Die Suche ist begrenzt; weitere Treffer sind möglich.", bundle: .main,
            ))
        }
        if !unavailableAccounts.isEmpty {
            let names = unavailableAccounts.joined(separator: ", ")
            sections.append(String(
                localized: "Postfach in \(names) nicht verfügbar; übrige erlaubte Accounts wurden weiter durchsucht.",
                bundle: .main,
            ))
        }

        var rows: [String] = []
        var omitted = 0
        for row in result.messages {
            let row = boundedRow(row)
            let candidate = sections + rows + [row]
            if candidate.joined(separator: "\n\n").count + omissionReserve <= maximumCharacters {
                rows.append(row)
            } else {
                omitted += 1
            }
        }
        sections.append(contentsOf: rows)
        if omitted > 0 {
            sections.append(String(
                localized: "\(omitted) Treffer wurden wegen der Chatgrößenbegrenzung ausgelassen.",
                bundle: .main,
            ))
        }
        return sections.joined(separator: "\n\n")
    }

    private static func boundedRow(_ row: OrchestratorMailRow) -> String {
        let text = "\(row.account) · \(row.mailbox) · \(row.receivedAt)\n"
            + "\(row.sender)\n\(row.subject)\n\(row.excerpt)"
        guard text.count > maximumRowCharacters else { return text }
        let prefixCharacters = maximumRowCharacters - 100
        let omitted = text.count - prefixCharacters
        return String(text.prefix(prefixCharacters))
            + "\n[\(omitted) Zeichen dieses Treffers wegen der Chatgrößenbegrenzung ausgelassen.]"
    }
}
