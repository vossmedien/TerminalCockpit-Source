import ClaudeCLIAdapter
import CoreDomain
import CryptoKit
import Foundation
import SessionFeature
import TerminalAPI

/// API consoles acknowledge native stdin admission, not a TUI prompt disappearing. A Return is never retried.
@MainActor
enum CockpitClaudeAPIInput {
    @MainActor final class Attempt {
        let runtime: WorkspaceSessionRuntime
        let account: AccountID
        let conversation: UUID
        let process: TerminalProcessIdentity
        let inputGeneration: UInt64
        let baseline: ClaudeAPIInputReceipt
        let digest: String
        let identity: String
        let isIdentified: Bool
        let question: ClaudeAPIQuestion?
        let answerID = UUID()
        let permit: CockpitGlobalStopPermit
        var returned = false

        init?(
            _ runtime: WorkspaceSessionRuntime, baseline: ClaudeAPIInputReceipt, digest: String,
            conditions: TypingConditions, permit: CockpitGlobalStopPermit,
        ) {
            guard let conversation = runtime.threadID.flatMap(UUID.init(uuidString:)),
                  let pid = runtime.lifecycle.processIdentifier, let process = TerminalProcessIdentity.capture(pid),
                  let generation = runtime.lifecycle.userInputGeneration else { return nil }
            self.runtime = runtime
            account = runtime.accountID
            self.conversation = conversation
            self.process = process
            inputGeneration = generation
            self.baseline = baseline
            self.digest = digest
            identity = conditions.identity
            isIdentified = conditions.instructionID != nil
            question = conditions.apiQuestion?.question
            self.permit = permit
        }

        func validate(_ store: WorkspaceSessionRuntimeStore) throws {
            try Task.checkCancellation()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitScopeStopLatch.shared.requireAllowed(session: runtime.sessionID)
            guard store.runtime(for: runtime.sessionID) === runtime, runtime.accountID == account,
                  runtime.threadID.flatMap(UUID.init(uuidString:)) == conversation, runtime.lifecycle.isRunning,
                  runtime.lifecycle.processIdentifier == process.processIdentifier,
                  TerminalProcessIdentity.capture(process.processIdentifier) == process,
                  runtime.lifecycle.userInputGeneration == inputGeneration else { throw SessionInputNotWanted() }
        }

        func read() -> ClaudeAPIInputReceipt? {
            ClaudeUsageBridge.apiConsoleInput(
                tile: runtime.sessionID.rawValue, conversation: conversation, process: process.processIdentifier,
                startedAt: Date(timeIntervalSince1970: Double(process.seconds) + Double(process.microseconds) /
                    1_000_000),
            )
        }
    }

    /// Retains uncertainty across caller retries; durable native sending fences handle GUI restarts.
    static var attempts: [SessionID: Attempt] = [:]
    /// Cancelled or confirmed instructions cannot replay; a new instruction may use the same words.
    private static var retiredInstructions: [SessionID: Set<String>] = [:]

    /// Evidence for the existing composer guard, never a replacement for its receipt/authority checks.
    static func ownsDraft(_ text: String, sessionID: SessionID, store: WorkspaceSessionRuntimeStore) -> Bool {
        guard let attempt = attempts[sessionID], !attempt.returned,
              (try? attempt.validate(store)) != nil,
              attempt.digest == SHA256.hash(data: Data(text.utf8)).map({ String(format: "%02x", $0) }).joined(),
              let current = attempt.read(), current.instanceID == attempt.baseline.instanceID,
              current.acceptedID == attempt.baseline.acceptedID, current.draftDigest == attempt.digest
        else { return false }
        return true
    }

    static func send(
        _ text: String, runtime: WorkspaceSessionRuntime, store: WorkspaceSessionRuntimeStore,
        submissionConfirmed: (@MainActor () async throws -> Bool)?, conditions: TypingConditions,
    ) async throws {
        let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        do {
            try await sendAttempt(
                text, digest: digest, runtime: runtime, store: store,
                submissionConfirmed: submissionConfirmed, conditions: conditions,
            )
        } catch let error as SessionInputNotWanted {
            if let attempt = attempts[runtime.sessionID], attempt.identity == conditions.identity {
                retire(attempt)
            }
            throw error
        }
    }

    private static func sendAttempt(
        _ text: String, digest: String, runtime: WorkspaceSessionRuntime, store: WorkspaceSessionRuntimeStore,
        submissionConfirmed: (@MainActor () async throws -> Bool)?, conditions: TypingConditions,
    ) async throws {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        if let attempt = attempts[runtime.sessionID] {
            do { try attempt.validate(store) } catch is SessionInputNotWanted { retire(attempt) }
        }
        let retired = retiredInstructions[runtime.sessionID] ?? []
        // No source identity: a later legacy call cannot prove that the cancelled text is a new instruction.
        guard !retired.contains(conditions.identity),
              conditions.instructionID != nil || !retired.contains("legacy:\(digest)") else {
            throw SessionInputNotWanted()
        }
        if let attempt = attempts[runtime.sessionID] {
            try attempt.validate(store)
            guard attempt.identity == conditions.identity, attempt.digest == digest, attempt.returned,
                  attempt.question == conditions.apiQuestion?.question else {
                throw SessionInputNotReady()
            }
            return try await confirm(
                attempt, store: store, conditions: conditions, submissionConfirmed: submissionConfirmed,
            )
        }
        let attempt = try prepare(text, digest: digest, conditions: conditions, runtime: runtime, permit: permit)
        try attempt.validate(store)
        if conditions.apiQuestion != nil {
            try await sendQuestion(text, attempt: attempt, store: store, conditions: conditions)
            return try await confirm(attempt, store: store, conditions: conditions, submissionConfirmed: nil)
        }
        try await sendReady(
            text,
            attempt: attempt,
            store: store,
            conditions: conditions,
            submissionConfirmed: submissionConfirmed,
        )
    }

    private static func sendReady(
        _ text: String, attempt: Attempt, store: WorkspaceSessionRuntimeStore, conditions: TypingConditions,
        submissionConfirmed: (@MainActor () async throws -> Bool)?,
    ) async throws {
        let runtime = attempt.runtime, digest = attempt.digest
        if try await submissionConfirmed?() == true {
            try attempt.validate(store)
            return
        }
        // A legacy retry has no durable attempt identity. An old identical admission is ambiguous,
        // not confirmation of this invocation and never permission to replay it after a GUI crash.
        guard attempt.baseline.ready,
              conditions.instructionID != nil || (attempt.baseline.acceptedDigest != digest
                  && attempt.baseline.submittedDigest != digest) else {
            throw SessionInputNotReady()
        }
        try requireNoUserInput(runtime)
        try await authorize(conditions)
        try attempt.validate(store)
        guard let current = attempt.read(), current.ready, current == attempt.baseline else {
            throw SessionInputNotReady()
        }
        try paste(text, attempt: attempt, conditions: conditions)
        try await confirm(
            attempt, store: store, conditions: conditions, submissionConfirmed: submissionConfirmed,
        )
    }
}

extension CockpitClaudeAPIInput {
    private static func retire(_ attempt: Attempt, cancelled: Bool = true) {
        let id = attempt.runtime.sessionID
        guard attempts[id] === attempt else { return }
        retiredInstructions[id, default: []].insert(attempt.identity)
        if cancelled, !attempt.isIdentified {
            retiredInstructions[id, default: []].insert("legacy:\(attempt.digest)")
        }
        attempts[id] = nil
        ClaudeUnsentMessages.pending[id] = nil
        ClaudeUnsentMessages.processes[id] = nil
        // Leave the actual draft untouched: only the user may resolve their edited input.
    }

    private static func paste(_ text: String, attempt: Attempt, conditions: TypingConditions) throws {
        let runtime = attempt.runtime
        attempts[runtime.sessionID] = attempt
        ClaudeUnsentMessages.pending[runtime.sessionID] = text
        ClaudeUnsentMessages.processes[runtime.sessionID] = attempt.process.processIdentifier
        // This known console supports bracketed input; do not depend on an offscreen renderer's mode snapshot.
        conditions.willSendBytes?()
        try runtime.lifecycle.send(Data(("\u{1B}[200~" + text + "\u{1B}[201~").utf8))
        try conditions.afterSuccessfulPaste?(runtime.lifecycle)
    }

    private static func prepare(
        _ text: String, digest: String, conditions: TypingConditions,
        runtime: WorkspaceSessionRuntime, permit: CockpitGlobalStopPermit,
    ) throws -> Attempt {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.unicodeScalars.allSatisfy({ $0.value >= 32 || $0 == "\n" || $0 == "\t" }),
              let conversation = runtime.threadID.flatMap(UUID.init(uuidString:)),
              let pid = runtime.lifecycle.processIdentifier, let process = TerminalProcessIdentity.capture(pid),
              let baseline = ClaudeUsageBridge.apiConsoleInput(
                  tile: runtime.sessionID.rawValue, conversation: conversation, process: pid,
                  startedAt: Date(timeIntervalSince1970: Double(process.seconds) + Double(process.microseconds) /
                      1_000_000),
              ),
              let attempt = Attempt(
                  runtime,
                  baseline: baseline,
                  digest: digest,
                  conditions: conditions,
                  permit: permit,
              ),
              attempt.process == process
        else { throw SessionInputNotReady() }
        return attempt
    }

    private static func confirm(
        _ attempt: Attempt, store: WorkspaceSessionRuntimeStore,
        conditions: TypingConditions, submissionConfirmed: (@MainActor () async throws -> Bool)?,
    ) async throws {
        let deadline = conditions.now().addingTimeInterval(min(conditions.confirmationWait, 300))
        while conditions.now() < deadline {
            try attempt.validate(store)
            guard let current = attempt.read(), current.instanceID == attempt.baseline.instanceID else {
                throw SessionInputNotReady()
            }
            if attempt.returned, confirmed(attempt, by: current) {
                _ = try await submissionConfirmed?()
                try attempt.validate(store)
                retire(attempt, cancelled: false)
                return
            }
            if let question = attempt.question, current.question != question {
                throw SessionInputNotWanted()
            }
            if !attempt.returned, current.draftDigest == attempt.digest {
                do {
                    try await submit(attempt, store: store, conditions: conditions)
                } catch is SessionInputNotReady {
                    // Only this still-owned paste may wait. No Return is repeated, even after a timeout.
                }
            }
            try await conditions.sleep(.milliseconds(250))
        }
        throw ClaudeMigrationError("Die Eingabe wurde noch nicht bestätigt; der Auftrag bleibt in der Warteschlange.")
    }

    private static func submit(
        _ attempt: Attempt, store: WorkspaceSessionRuntimeStore,
        conditions: TypingConditions,
    ) async throws {
        try await authorize(conditions)
        try requireNoUserInput(attempt.runtime)
        guard let current = attempt.read(), current.instanceID == attempt.baseline.instanceID,
              current.acceptedID == attempt.baseline.acceptedID, current.draftDigest == attempt.digest
        else { throw SessionInputNotReady() }
        try attempt.validate(store)
        attempt.returned = true // A partial/failed write is uncertain too; never replay it.
        conditions.willSendBytes?()
        try attempt.runtime.lifecycle.send(Data("\r".utf8))
    }
}
