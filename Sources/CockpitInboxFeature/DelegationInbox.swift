import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Work a session hands to the coordinator through the Cockpit MCP tool `cockpit_delegate`.
public struct DelegationRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let task: String
    /// "deepseek", "codex", "claude" or nil for the coordinator's choice.
    public var provider: String?
    public let reason: String?
    public let workingDirectory: String
    /// The helper's parent processes; one of them is the requesting session's CLI.
    public let processAncestors: [Int32]
    /// Set when the session's CLI passes the Cockpit tile ID to its MCP servers.
    public let sessionID: String?
    /// Set for Codex sessions, whose tools run in the account's shared app-server.
    public var accountID: String?
    /// Native thread explicitly confirmed by a managed caller whose helper lacks the tile environment.
    public var sourceThreadID: String?
    /// True only when the helper admitted an explicit native source group for the app's final binding check.
    public var sourceBindingIsExplicit: Bool?
    /// Acceptance criteria, owned files, non-goals, check budget and stop condition; nil in older requests.
    public var contract: DelegationContract?
    /// Set instead of a session by an agent outside the Cockpit (a CLI in a terminal). A declared
    /// identity only: it names whose receipt this is and grants no right of its own.
    public var externalAgentID: String?
    /// An external agent that accepts and integrates the result itself (`keep_acceptance`); nil otherwise.
    public var requesterAccepts: Bool?
    /// The worker's own goal, for a request that comes without a coordinator plan.
    public var goal: String?
    /// An account the worker must run on (UUID or exact alias); never replaced by a default.
    public var account: String?
    /// A registered project folder to start the worker in (e.g. from a chat); nil keeps the requester's.
    public var targetProject: String?
    /// The worker's model and effort; checked against the worker account's catalog, never replaced.
    public var model: String?
    public var reasoning: String?
    /// Why a project lead's worker needs exactly `model`; without it the lead's model is ignored.
    public var modelReason: String?
    /// The worker starts in its provider's native plan mode; nil or false: without a plan.
    public var planFirst: Bool?
    /// How demanding the work is; mapped to model and effort only when neither is given.
    public var taskClass: DelegationTaskClass?
    /// Where the worker may start: `local` keeps it on this Mac, `auto` (or nil) lets the Cockpit place it.
    public var placement: DelegationPlacement?
    /// Optional D3 plan; dependencies name earlier delegation IDs, never forward references.
    public var planID: String?
    public var dependsOn: [String]?
    /// An earlier delegation of the same lead whose work this one carries on (its line, `DelegationLine`).
    public var continues: String?
    /// TC#169: the board issue (number in the project's repository) a lead's worker binds on start, or
    /// the stated reason for work without one (`ticket: "kein Ticket: <Grund>"`); nil in older requests.
    public var boardIssue: Int?
    /// Multi-ticket wave (3-6 related tickets bundled into one work package); nil in single-ticket requests.
    public var boardIssues: [Int]?
    public var boardIssueWaiver: String?
    /// Mode A (`swarm_wave`) vs Mode B (`single`, default); nil in older requests.
    public var executionMode: DelegationExecutionMode?
    /// Native agent mode (`standard`, `plan`, `teamwork`, `goal`); nil when omitted.
    public var agentMode: NativeAgentMode?
    /// Explicit lead override to start despite overlapping `owned_files` (`<= maxAllowOverlapLength`).
    public var allowOverlap: String?
    public let createdAt: Date

    public static let maxAllowOverlapLength = 500
    public static let maxWaveTickets = 8

    /// All board issue numbers bound by this request, deduplicated in order.
    public var allBoardIssues: [Int] {
        var seen: Set<Int> = []
        var result: [Int] = []
        for number in (boardIssues ?? []) + (boardIssue.map { [$0] } ?? [])
            where number > 0 && seen.insert(number).inserted {
            result.append(number)
        }
        return result
    }

    public init(
        id: String = String(UUID().uuidString.prefix(8)).lowercased(), task: String, provider: String?,
        reason: String?, workingDirectory: String, processAncestors: [Int32], sessionID: String?,
        createdAt: Date = Date(),
    ) {
        self.id = id
        self.task = task
        self.provider = provider
        self.reason = reason
        self.workingDirectory = workingDirectory
        self.processAncestors = processAncestors
        self.sessionID = sessionID
        self.createdAt = createdAt
    }
}

/// A worker's result for a delegation, sent with the MCP tool `cockpit_report`.
public struct DelegationReport: Codable, Equatable, Sendable {
    public let delegationID: String
    public let summary: String
    /// Missing in reports written before the outcome existed; they count as success.
    public let outcome: DelegationOutcome?
    /// Worktree, branch or file the result is in.
    public let path: String?
    public let nextStep: String?
    /// Optional "Kann" remarks: never a blocker, never a change request; nil when none (and in old reports).
    public let hints: [String]?
    /// Per-ticket wave acknowledgement (`ticket_results` in `cockpit_report`); nil for single-ticket reports.
    public let ticketResults: [WaveTicketResult]?
    public let completesTicket: Bool? // TC#376, counted only for the report's noted commit; nil: free text decides
    public let createdAt: Date

    public init(
        delegationID: String, summary: String, outcome: DelegationOutcome? = nil, path: String? = nil,
        nextStep: String? = nil, hints: [String]? = nil, ticketResults: [WaveTicketResult]? = nil,
        completesTicket: Bool? = nil, createdAt: Date = Date(),
    ) {
        self.delegationID = delegationID
        self.summary = summary
        self.outcome = outcome
        self.path = path
        self.nextStep = nextStep
        self.hints = hints?.isEmpty == true ? nil : hints
        self.ticketResults = ticketResults?.isEmpty == true ? nil : ticketResults
        (self.completesTicket, self.createdAt) = (completesTicket, createdAt)
    }

    /// The summary the lead reviews: per-ticket wave outcomes and non-blocking hints follow the summary.
    public var reviewSummary: String {
        var text = summary
        if let ticketResults, !ticketResults.isEmpty {
            let lines = ticketResults.map { "- #\($0.ticket) [\($0.status)]: \($0.evidence)" }
            text += "\n\nTicket-Ergebnisse:\n" + lines.joined(separator: "\n")
        }
        if let hints {
            text += "\n\nHinweise (Kann, kein Blocker):\n" + hints.map { "- " + $0 }.joined(separator: "\n")
        }
        return text
    }
}

/// A folder the MCP helper writes requests and reports into and the app takes them from.
public struct DelegationInbox: Sendable {
    public static let environmentKey = "TERMINAL_COCKPIT_DELEGATION_INBOX"
    public static let sessionKey = "TERMINAL_COCKPIT_SESSION_ID"
    public static let accountKey = "TERMINAL_COCKPIT_ACCOUNT_ID"
    public static let coordinatorSourceKey = "TERMINAL_COCKPIT_COORDINATOR_SOURCE_ID"

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static var standard: DelegationInbox {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return .init(directory: support.appending(path: "Terminal Cockpit/Delegations", directoryHint: .isDirectory))
    }

    public func submit(_ request: DelegationRequest) throws {
        try request.validateDependencies()
        try write(request, name: "request-\(request.id).json")
    }

    public func submit(_ report: DelegationReport) throws {
        try write(report, name: "report-\(report.delegationID)-\(UUID().uuidString.prefix(8)).json")
    }

    /// The receipt of an external agent's delegation; it stays after the request was taken.
    public func save(_ receipt: ExternalDelegationReceipt) throws {
        try write(withdrawalKept(receipt), name: ExternalDelegationReceipt.fileName(receipt.id))
    }

    /// Only the agent that asked reads its receipt: another agent ID finds nothing.
    public func externalReceipt(id: String, agentID: String) -> ExternalDelegationReceipt? {
        externalReceipt(id: id).flatMap { $0.externalAgentID == agentID ? $0 : nil }
    }

    /// The app's own read, whoever asked; the helper only hands a receipt to its agent.
    public func externalReceipt(id: String) -> ExternalDelegationReceipt? {
        guard ExternalDelegationReceipt.isValidID(id) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let url = directory.appending(path: ExternalDelegationReceipt.fileName(id))
        return (try? Data(contentsOf: url)).flatMap { try? decoder.decode(ExternalDelegationReceipt.self, from: $0) }
    }

    /// Takes the waiting requests, oldest first; each stays as a planning file until `finishPlanning`.
    public func takeRequests() -> [DelegationRequest] {
        claimRequests()
    }

    /// Takes only the named waiting requests; the launch hold leaves every other one in place.
    public func takeRequests(ids: Set<String>) -> [DelegationRequest] {
        ids.isEmpty ? [] : claimRequests(ids: ids)
    }

    /// How many requests wait to be taken; nothing is claimed or read (the launch hold's count).
    public func waitingRequestCount() -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.count { $0.hasPrefix("request-") && $0.hasSuffix(".json") }
    }

    public func takeReports() -> [DelegationReport] {
        take(prefix: "report-").sorted { $0.createdAt < $1.createdAt }
    }

    func write(_ value: some Encodable, name: String) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let file = directory.appending(path: name)
        try encoder.encode(value).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func take<Value: Decodable>(prefix: String) -> [Value] {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }.compactMap { name in
            let url = directory.appending(path: name)
            defer { try? FileManager.default.removeItem(at: url) }
            return (try? Data(contentsOf: url)).flatMap { try? decoder.decode(Value.self, from: $0) }
        }
    }
}

public extension DelegationRequest {
    var hasDependencyPlan: Bool {
        planID != nil || dependsOn != nil
    }

    /// Validate without silently dropping malformed, duplicate or self references.
    func validateDependencies() throws {
        guard hasDependencyPlan else { return }
        guard let planID, ExternalDelegationReceipt.isValidAgentID(planID),
              ExternalDelegationReceipt.isValidID(id),
              externalAgentID == nil, sessionID != nil,
              (dependsOn ?? []).count <= 12,
              (dependsOn ?? []).allSatisfy({ ExternalDelegationReceipt.isValidID($0) && $0 != id }),
              Set(dependsOn ?? []).count == (dependsOn ?? []).count
        else { throw DelegationDependencyError.invalid }
    }
}

public enum DelegationDependencyError: LocalizedError, Equatable {
    case invalid, waiting
    case overlap(holder: String, files: [String])
    case deviceBusy(holder: String, devices: [String])

    public var isWaiting: Bool {
        switch self {
        case .waiting, .overlap, .deviceBusy: true
        case .invalid: false
        }
    }

    public var isOverlap: Bool {
        switch self {
        case .overlap, .deviceBusy: true
        case .invalid, .waiting: false
        }
    }

    public var busyDevices: [String] {
        if case let .deviceBusy(_, devices) = self {
            return devices
        }
        return []
    }

    public var errorDescription: String? {
        switch self {
        case .invalid:
            "Plan oder Abhängigkeiten sind unbekannt, verändert oder nicht an denselben Projektlead gebunden."
        case .waiting:
            "Die Vorgänger warten auf die aktuelle ausdrückliche Leadabnahme."
        case let .overlap(holder, files):
            "wartet auf \(holder) wegen \(files.joined(separator: ", "))"
        case let .deviceBusy(holder, devices):
            "Gerät belegt: wartet auf \(holder) wegen \(devices.joined(separator: ", "))"
        }
    }
}

public extension DelegationInbox {
    /// Waiting for acceptance is not an interrupted model turn and spends no restart retry.
    func retainDependencyPlanning(_ request: DelegationRequest) throws {
        try write(request, name: Self.planningPrefix + request.id + ".json")
        let retried = directory.appending(path: Self.replanningPrefix + request.id + ".json")
        if FileManager.default.fileExists(atPath: retried.path) {
            try FileManager.default.removeItem(at: retried)
        }
    }
}
