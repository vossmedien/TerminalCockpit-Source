import AppKit
import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Diagnostics
import Foundation
import ReleaseChannelFeature

/// Read-only presentation of the native transcript, using the existing incremental reader/cache.
enum ClaudeAPISessionTranscriptModel {
    struct Binding: Hashable, Sendable {
        let accountID: AccountID
        let conversation: UUID
        let directory: URL
        let configurationDirectory: URL
    }

    struct Entry: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable { case user, assistant, tool, note }
        let id: String
        let kind: Kind
        let text: String
        let detail: String?
        let isRunning: Bool
        let isError: Bool
        /// Consecutive tool calls share one compact transcript line.
        var toolCount = 1

        var title: String {
            switch kind {
            case .user: "Du"
            case .assistant: "Claude"
            case .tool: isError ? "Werkzeug · Fehler" : (isRunning ? "Werkzeug · läuft" : "Werkzeug")
            case .note: "Notiz"
            }
        }

        var displayText: String {
            toolCount > 1 ? text + "  +\(toolCount - 1)" : text
        }
    }

    @MainActor
    static func binding(for session: WorkspaceSession) -> Binding? {
        let accounts = ClaudeAccountsController.shared
        guard accounts.account(session.accountID)?.isAPI == true,
              let configuration = accounts.configurationDirectory(for: session.accountID),
              let conversation = session.threadID.flatMap(UUID.init(uuidString:))
        else { return nil }
        return Binding(
            accountID: session.accountID, conversation: conversation,
            directory: URL(fileURLWithPath: session.path),
            configurationDirectory: configuration,
        )
    }

    /// Called only off the main actor. The cache follows complete native JSONL records, not tokens.
    static func read(_ binding: Binding) -> [Entry]? {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: binding.conversation, workingDirectory: binding.directory,
            configurationDirectory: binding.configurationDirectory,
        )
        return ClaudeSubagentTranscriptReader.steps(url).map(project)
    }

    static func project(_ steps: [ClaudeSubagentStep]) -> [Entry] {
        var entries: [Entry] = []
        for step in steps {
            guard !isPresentationNoise(step) else { continue }
            let raw = redacted(step.text)
            let kind: Entry.Kind = if step.kind == .task {
                isCockpitNote(raw) ? .note : .user
            } else {
                step.kind == .tool ? .tool : .assistant
            }
            let text = kind == .tool ? displayToolText(raw) : sanitizedText(raw)
            guard kind == .tool || !text.isEmpty else { continue }
            if kind == .assistant, let last = entries.last, last.kind == .assistant {
                entries[entries.count - 1] = mergingAssistant(last, text: text, step: step)
                continue
            }
            if kind == .tool, let last = entries.last, last.kind == .tool {
                entries[entries.count - 1] = mergingTool(last, step: step)
                continue
            }
            entries.append(Entry(
                id: step.id, kind: kind, text: text,
                detail: kind == .tool
                    ? (step.isError ? shortToolDetail(step.detail.map(redacted)) : nil)
                    : step.detail.map(redacted),
                isRunning: step.isRunning, isError: step.isError,
            ))
        }
        return entries
    }

    private static func mergingAssistant(
        _ last: Entry, text: String, step: ClaudeSubagentStep,
    ) -> Entry {
        Entry(
            id: last.id, kind: .assistant, text: last.text + "\n\n" + text,
            detail: last.detail, isRunning: last.isRunning || step.isRunning,
            isError: last.isError || step.isError,
        )
    }

    private static func mergingTool(_ last: Entry, step: ClaudeSubagentStep) -> Entry {
        let error = last.isError || step.isError
        let detail = if error {
            last.detail ?? shortToolDetail(step.detail.map(redacted))
        } else {
            last.detail
        }
        return Entry(
            id: last.id, kind: .tool, text: last.text, detail: detail,
            isRunning: last.isRunning || step.isRunning, isError: error,
            toolCount: last.toolCount + 1,
        )
    }

    /// Tool discovery and its own argument echo are plumbing, not conversation.
    private static func isPresentationNoise(_ step: ClaudeSubagentStep) -> Bool {
        if step.kind == .tool {
            return step.text.hasPrefix("ToolSearch ·")
        }
        guard step.kind == .task else { return false }
        let text = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("<task-notification>") || text.hasPrefix("<system-reminder>")
            || text.hasPrefix("<local-command") || text.hasPrefix("<command-name>")
    }

    private static func isCockpitNote(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[Cockpit-Notiz")
    }

    /// Token counters, relay envelopes and reminder blocks are transport metadata, not prose.
    private static func sanitizedText(_ text: String) -> String {
        var value = text
        value = value.replacingOccurrences(
            of: #"<total_tokens>[\s\S]*?</total_tokens>"#, with: "", options: .regularExpression,
        )
        value = value.replacingOccurrences(
            of: #"</?cockpit-relay[^>]*>"#, with: "", options: .regularExpression,
        )
        value = value.replacingOccurrences(
            of: #"<system-reminder>[\s\S]*?</system-reminder>"#, with: "", options: .regularExpression,
        )
        value = value.replacingOccurrences(
            of: #"^\[Cockpit-Notiz[^\]]*\]\s*"#, with: "", options: .regularExpression,
        )
        value = value.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `mcp__terminal_cockpit__cockpit_sessions` is the tool's registration name, not a sentence.
    private static func displayToolText(_ text: String) -> String {
        let parts = text.split(separator: " · ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let name = parts.first ?? text
        let argument = parts.count > 1 ? String(parts[1].prefix(120)) : ""
        let readable = switch name {
        case "mcp__terminal_cockpit__cockpit_sessions": "Cockpit · Sessions"
        case "mcp__terminal_cockpit__cockpit_report": "Cockpit · Bericht"
        case "mcp__terminal_cockpit__cockpit_note": "Cockpit · Notiz"
        case "mcp__terminal_cockpit__cockpit_delegate": "Cockpit · Delegation"
        case "mcp__terminal_cockpit__cockpit_orchestrator_message": "Cockpit · Orchestrator"
        default: name.hasPrefix("mcp__terminal_cockpit__")
            ? "Cockpit · " + name.dropFirst("mcp__terminal_cockpit__".count) : name
        }
        return argument.isEmpty ? readable : readable + " · " + argument
    }

    /// A failed tool keeps one short line of evidence; successful output belongs to the terminal.
    private static func shortToolDetail(_ detail: String?) -> String? {
        guard let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty else { return nil }
        return String(detail.prefix(240))
    }

    private static func redacted(_ text: String) -> String {
        SensitiveValueRedactor().redactSecrets(text).replacingOccurrences(
            of: "sk-ant-[A-Za-z0-9_-]+", with: "[API-Schlüssel verborgen]", options: .regularExpression,
        )
    }

    @MainActor
    static func document(_ entries: [Entry]) -> NSAttributedString {
        let document = NSMutableAttributedString()
        for entry in entries {
            let start = document.length
            if entry.kind == .tool {
                document.append(CockpitMarkdownAttributedText.inline(
                    entry.title + "  " + entry.displayText,
                    font: .monospacedSystemFont(ofSize: 11, weight: .regular),
                    color: entry.isError ? .systemRed : .secondaryLabelColor,
                ))
                document.append(NSAttributedString(string: "\n"))
            } else {
                document.append(CockpitMarkdownAttributedText.inline(
                    entry.title + "\n\n", font: .systemFont(ofSize: 12, weight: .semibold),
                    color: entry.isError ? .systemRed : .secondaryLabelColor,
                ))
                document.append(CockpitMarkdownAttributedText.render(entry.text))
            }
            if let detail = entry.detail, !detail.isEmpty {
                document.append(NSAttributedString(string: detail + (entry.kind == .tool ? "\n" : "\n\n"), attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: entry.kind == .tool ? 10 : 12, weight: .regular),
                    .foregroundColor: entry.isError ? NSColor.systemRed : NSColor.secondaryLabelColor,
                ]))
            }
            let bubbleKind = switch entry.kind {
            case .user: "user"
            case .tool: "tool"
            case .assistant: "coordinator"
            case .note: "internal"
            }
            document.addAttributes([
                OrchestrationChatDocument.messageID: entry.id,
                OrchestrationChatDocument.bubbleKind: bubbleKind,
            ], range: NSRange(location: start, length: document.length - start))
        }
        // A native transcript is content, never an authorization to run historical cockpit links.
        document.removeAttribute(.link, range: NSRange(location: 0, length: document.length))
        return document
    }
}
