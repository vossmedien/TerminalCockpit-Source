import AutomationDomain
import Foundation
import MailboxFeature

/// Apple Mail adapter. It only asks the scripting dictionary for values and exposes no flag or mailbox mutation.
public actor AppleMailReader: MailboxReading {
    public nonisolated let program = MailProgramDescriptor.appleMail
    let runner: AppleMailScriptRunning

    public init(runner: AppleMailScriptRunning = AppleMailScriptRunner()) {
        self.runner = runner
    }

    public func discover() async throws -> MailSourceCatalog {
        let result: AppleMailCatalogResponse = try await request(AppleMailScripts.discover, arguments: [])
        guard result.isValid else { throw MailboxReadError.malformedResponse }
        return MailSourceCatalog(
            source: program, accounts: result.accounts.map(MailAccount.init),
            mailboxes: result.mailboxes.map(Mailbox.init), observedAt: Date(),
        )
    }

    public func search(_ query: MailQuery) async throws -> [MailMessageSnapshot] {
        try await searchResult(query).messages
    }

    public func searchResult(_ query: MailQuery) async throws -> MailSearchResult {
        let data = try JSONEncoder().encode(AppleMailQuery(query))
        let response: AppleMailMessagesResponse = try await request(AppleMailScripts.search, arguments: [data])
        guard response.unsupportedAccount != true else { throw MailboxReadError.unsupportedAccount }
        guard response.messages.count <= query.resultLimit,
              let completeness = response.completeness,
              let coverageIssues = response.coverageIssues,
              coverageIssues.count <= MailSearchResult.maximumCoverageIssueCount,
              Set(coverageIssues).count == coverageIssues.count,
              completeness != .unknown,
              completeness != .complete || coverageIssues.isEmpty
        else { throw MailboxReadError.malformedResponse }
        return try .init(
            messages: response.messages.map { try $0.snapshot() }, completeness: completeness,
            coverageIssues: coverageIssues, observedAt: Date(),
        )
    }

    public func message(for reference: MailMessageReference) async throws -> MailMessageSnapshot {
        guard reference.sourceID == .appleMail else { throw MailboxReadError.notFound }
        let data = try JSONEncoder().encode(AppleMailReference(reference))
        let response: AppleMailMessagesResponse = try await request(AppleMailScripts.message, arguments: [data])
        guard response.messages.count == 1,
              let message = response.messages.first else { throw MailboxReadError.notFound }
        let snapshot = try message.snapshot()
        guard snapshot.reference == reference else { throw MailboxReadError.malformedResponse }
        return snapshot
    }

    private func request<Response: Decodable>(_ script: String, arguments: [Data]) async throws -> Response {
        do {
            let output = try await runner.run(script: script, arguments: arguments)
            return try JSONDecoder().decode(Response.self, from: output)
        } catch let error as MailboxReadError {
            throw error
        } catch is DecodingError {
            throw MailboxReadError.malformedResponse
        } catch is CancellationError {
            throw MailboxReadError.cancelled
        } catch {
            throw MailboxReadError.unavailable
        }
    }
}

private struct AppleMailQuery: Encodable {
    let sender: String?
    let accountID: String?
    let mailboxID: String?
    let subject: String?
    let receivedAfter: TimeInterval?
    let receivedBefore: TimeInterval?
    let resultLimit: Int

    init(_ query: MailQuery) {
        sender = query.sender; accountID = query.accountID; mailboxID = query.mailboxID; subject = query.subject
        receivedAfter = query.receivedAfter?.timeIntervalSince1970; receivedBefore = query.receivedBefore?
            .timeIntervalSince1970
        resultLimit = query.resultLimit
    }
}

private struct AppleMailReference: Encodable {
    let id: String
    let accountID: String
    let mailboxID: String

    init(_ reference: MailMessageReference) {
        id = reference.id; accountID = reference.accountID; mailboxID = reference.mailboxID
    }
}

private struct AppleMailCatalogResponse: Decodable {
    let accounts: [AppleMailAccount]
    let mailboxes: [AppleMailMailbox]

    var isValid: Bool {
        accounts.count <= 200 && mailboxes.count <= 5000
            && accounts.allSatisfy { $0.id.count <= 500 && $0.name.count <= 1000 }
            && mailboxes.allSatisfy {
                $0.id.count <= 2000 && $0.accountID.count <= 500 && $0.name.count <= 1000
                    && $0.path.count <= 64 && $0.path.allSatisfy { $0.count <= 1000 }
            }
    }
}

private struct AppleMailAccount: Decodable {
    let id: String
    let name: String
}

private struct AppleMailMailbox: Decodable {
    let id: String
    let accountID: String
    let name: String
    let path: [String]
}

private extension MailAccount {
    init(_ value: AppleMailAccount) {
        self.init(id: value.id, name: value.name)
    }
}

private extension Mailbox {
    init(_ value: AppleMailMailbox) {
        self.init(
            id: value.id,
            accountID: value.accountID,
            name: value.name,
            path: value.path,
        )
    }
}

private struct AppleMailMessagesResponse: Decodable {
    let messages: [AppleMailMessage]
    let unsupportedAccount: Bool?
    let completeness: MailSearchCompleteness?
    let coverageIssues: [MailSearchCoverageIssue]?
}

private struct AppleMailMessage: Decodable {
    let id: String
    let accountID: String
    let mailboxID: String
    let messageID: String?
    let sender: String
    let subject: String
    let receivedAt: TimeInterval?
    let headers: [String: String]
    let body: String?
    let contentAvailability: MailContentAvailability
    let bodyIsTruncated: Bool
    let attachments: [AppleMailAttachment]

    func snapshot() throws -> MailMessageSnapshot {
        guard id.count <= 500, accountID.count <= 500, mailboxID.count <= 2000,
              sender.count <= 1000, subject.count <= 1000, headers.count <= 8,
              attachments.count <= 32, attachments.allSatisfy(\.isBounded)
        else { throw MailboxReadError.malformedResponse }
        return MailMessageSnapshot(
            reference: .init(
                id: id, sourceID: .appleMail, accountID: accountID, mailboxID: mailboxID,
                internetMessageID: messageID,
            ),
            sender: sender, subject: subject, receivedAt: receivedAt.map(Date.init(timeIntervalSince1970:)),
            headers: headers, body: body, contentAvailability: contentAvailability, bodyIsTruncated: bodyIsTruncated,
            attachments: attachments.map(MailAttachment.init), observedAt: Date(),
        )
    }
}

private struct AppleMailAttachment: Decodable {
    let id: String
    let name: String
    let mimeType: String?
    let byteCount: Int?
    let availability: MailAttachmentAvailability

    var isBounded: Bool {
        id.count <= 500 && name.count <= 1000 && (mimeType?.count ?? 0) <= 200
    }
}

private extension MailAttachment {
    init(_ value: AppleMailAttachment) {
        self.init(
            id: value.id,
            name: value.name,
            mimeType: value.mimeType,
            byteCount: value.byteCount,
            availability: value.availability,
        )
    }
}
