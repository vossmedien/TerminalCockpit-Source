import CoreDomain
import Foundation

/// One readable step of a native subagent's work, newest last.
public struct OrchestrationTranscriptEntry: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        /// The instruction the parent session gave the subagent.
        case task
        /// A final answer of the subagent.
        case message
        /// An intermediate update while the subagent works.
        case progress
        case command
        case fileChange
        /// A short summary of the subagent's reasoning.
        case reasoning
        /// Start of a turn; `date` and `durationMs` describe it.
        case turn
    }

    public let id: String
    public let kind: Kind
    public let text: String
    public let detail: String?
    public let isRunning: Bool
    public var date: Date?
    public var durationMs: Int?
    public var exitCode: Int?

    public init(
        id: String, kind: Kind, text: String, detail: String? = nil, isRunning: Bool = false,
        date: Date? = nil, durationMs: Int? = nil, exitCode: Int? = nil,
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.detail = detail
        self.isRunning = isRunning
        self.date = date
        self.durationMs = durationMs
        self.exitCode = exitCode
    }
}

public struct OrchestrationSubagentTranscript: Equatable, Sendable {
    public let threadID: String
    public let status: String
    public let isTurnActive: Bool
    public let entries: [OrchestrationTranscriptEntry]
    public let capturedAt: Date

    public init(
        threadID: String, status: String, isTurnActive: Bool,
        entries: [OrchestrationTranscriptEntry], capturedAt: Date = Date(),
    ) {
        self.threadID = threadID
        self.status = status
        self.isTurnActive = isTurnActive
        self.entries = entries
        self.capturedAt = capturedAt
    }
}

/// Reads the recent work of a verified native child of a supervised session.
public protocol OrchestrationSubagentTranscriptReading: Sendable {
    func subagentTranscript(
        for context: OrchestrationSessionContext, childThreadID: String,
    ) async throws -> OrchestrationSubagentTranscript
}

/// Interrupts current work of a verified native direct child without archiving its thread.
public protocol OrchestrationSubagentInterrupting: Sendable {
    /// Returns false when the child has already finished before the interrupt could be applied.
    func interruptSubagent(
        for context: OrchestrationSessionContext, childThreadID: String,
    ) async throws -> Bool
}

/// Interrupts the running turn of a supervised session on its own original native backend
/// (`turn/interrupt`), instead of a Ctrl-C into its terminal (TC#268 P4).
public protocol OrchestrationTurnInterrupting: Sendable {
    /// False when no turn was running. Throws `notManaged` when this runtime holds no original
    /// backend for the session; it never starts a server or resumes a thread.
    func interruptActiveTurn(
        for context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
}

public extension OrchestrationController {
    /// The session's own running turn, through the backend the Cockpit holds for it. A context
    /// that takes terminal input has none: `notManaged`, and the caller decides on its fallback.
    func interruptActiveTurn(
        sessionID: SessionID, authorize: @escaping @Sendable () async throws -> Void = {},
    ) async throws -> Bool {
        guard let context = currentContext(forSession: sessionID), !context.usesTerminalInput,
              let controller = runtime as? any OrchestrationTurnInterrupting
        else { throw OrchestrationError.notManaged }
        return try await controller.interruptActiveTurn(for: context, authorize: authorize)
    }

    /// The subagent's recent turns, read through its parent session's own app-server.
    func subagentTranscript(sessionID: SessionID, childThreadID: String) async throws
        -> OrchestrationSubagentTranscript {
        guard let context = currentContext(forSession: sessionID),
              let reader = runtime as? any OrchestrationSubagentTranscriptReading
        else { throw OrchestrationError.notManaged }
        return try await reader.subagentTranscript(for: context, childThreadID: childThreadID)
    }

    /// Stops only a current turn of a direct native child. It does not close or archive either
    /// the child thread or its parent session.
    func interruptSubagent(sessionID: SessionID, childThreadID: String) async throws -> Bool {
        guard let context = currentContext(forSession: sessionID),
              let controller = runtime as? any OrchestrationSubagentInterrupting
        else { throw OrchestrationError.notManaged }
        return try await controller.interruptSubagent(for: context, childThreadID: childThreadID)
    }
}
