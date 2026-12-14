import ClaudeCLIAdapter
import CoreDomain
import Foundation
import OrchestrationFeature

/// What the viewer shows for a Claude subagent, shell or monitor, read off the main thread from the
/// agent's own transcript or the shell's output file. Codex children go through the orchestration.
enum SessionBackgroundTranscript {
    static let outputEntryID = "output"

    /// Whether the Cockpit reads this item itself instead of asking the orchestration. A workflow
    /// run has no transcript of its own; the viewer lists its agents.
    static func readsItself(_ item: SessionBackgroundWork.Item) -> Bool {
        item.transcript != nil || item.output != nil || item.kind != .subagent
    }

    static func read(_ item: SessionBackgroundWork.Item) async -> OrchestrationSubagentTranscript? {
        let entries = await Task.detached(priority: .utility) { entries(for: item) }.value
        return entries.map {
            .init(
                threadID: item.id,
                status: item.isRunning ? "active" : "idle",
                isTurnActive: item.isRunning,
                entries: $0,
            )
        }
    }

    private static func entries(for item: SessionBackgroundWork.Item) -> [OrchestrationTranscriptEntry]? {
        if let transcript = item.transcript {
            return ClaudeSubagentTranscriptReader.steps(transcript)?.map(entry)
        }
        var entries: [OrchestrationTranscriptEntry] = []
        if let event = item.lastEvent {
            entries.append(.init(id: "event", kind: .progress, text: event, date: item.lastEventAt))
        }
        if let tail = item.output.flatMap({ ClaudeSubagentTranscriptReader.outputTail($0) }) {
            entries.append(.init(
                id: outputEntryID,
                kind: .command,
                text: item.label,
                detail: tail,
                isRunning: item.isRunning,
            ))
        }
        return entries
    }

    static func entry(_ step: ClaudeSubagentStep) -> OrchestrationTranscriptEntry {
        switch step.kind {
        case .task:
            .init(id: step.id, kind: .task, text: step.text, date: step.date)
        case .text:
            .init(id: step.id, kind: step.endsTurn ? .message : .progress, text: step.text, date: step.date)
        case .tool:
            .init(
                id: step.id, kind: .command, text: step.text, detail: step.detail, isRunning: step.isRunning,
                date: step.date, exitCode: step.isError ? 1 : nil,
            )
        }
    }
}
