import AppKit
import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import DesignSystem
import Foundation
import ReleaseChannelFeature
import SwiftUI

extension CanvasSessionStatus {
    var title: String {
        switch self {
        case .working: String(localized: "arbeitet", bundle: .main)
        case .idle: String(localized: "bereit", bundle: .main)
        case .question: String(localized: "Rückfrage", bundle: .main)
        case .stuck: String(localized: "hängt", bundle: .main)
        case .stopped: String(localized: "gestoppt", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .working: "play.circle.fill"
        case .idle: "circle"
        case .question: "questionmark.bubble.fill"
        case .stuck: "exclamationmark.triangle.fill"
        case .stopped: "stop.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .working: CockpitSignal.workingText
        case .idle: CockpitSignal.secondary
        case .question: CockpitSignal.actionText
        case .stuck: CockpitSignal.actionText
        case .stopped: CockpitSignal.trackOff
        }
    }
}

extension CanvasWorkerState {
    var title: String {
        switch self {
        case .open: String(localized: "Geplant", bundle: .main)
        case .running: String(localized: "Läuft", bundle: .main)
        case .reported: String(localized: "Gemeldet", bundle: .main)
        case .adopted: String(localized: "Übernommen", bundle: .main)
        }
    }

    var color: Color {
        switch self {
        case .open: CockpitSignal.trackOff
        case .running: CockpitSignal.working
        case .reported: CockpitSignal.review
        case .adopted: CockpitSignal.done
        }
    }
}

extension CanvasProvider {
    var symbol: String {
        RuntimeProviderDescriptor.resolved(runtimeProvider).canvasSymbol
    }
}

/// Texts shared by the node cards and their VoiceOver labels.
enum CanvasText {
    static func percent(_ remaining: Double) -> String {
        (remaining / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    static func quota(_ remaining: Double) -> String {
        String(localized: "Kontingent \(percent(remaining))", bundle: .main)
    }

    static func tokens(_ count: Int64) -> String {
        String(localized: "\(count.formatted(.number.notation(.compactName))) Tokens", bundle: .main)
    }

    /// Status as text, followed by what the session does when that says more ("Arbeitet · testet").
    static func statusLine(_ session: CanvasSessionInput) -> String {
        let title = statusTitle(session)
        guard let line = session.stateLine, line != title else { return title }
        return session.status == .working ? "\(title) · \(line)" : line
    }

    /// The shared word the sidebar and the tile show; the filter group's only without it.
    static func statusTitle(_ session: CanvasSessionInput) -> String {
        session.shared?.title ?? session.status.title
    }

    /// The card's second line: the open question first, then the goal, then the last message.
    static func detail(_ session: CanvasSessionInput) -> CanvasDetail {
        if let question = session.question.flatMap(plain) {
            return .init(kind: .question, text: question)
        }
        if let goal = session.goal.flatMap(plain) {
            return .init(kind: .goal, text: goal)
        }
        if let message = session.lastMessage.map(lastParagraph).flatMap(plain) {
            return .init(kind: .message, text: message)
        }
        return .init(kind: .none, text: String(localized: "Kein Ziel", bundle: .main))
    }

    /// One calm line from Markdown: no emphasis marks or line breaks; "_" in names stays.
    static func plain(_ text: String) -> String? {
        let words = NotificationPlainText.from(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.isEmpty ? nil : words
    }

    /// A message's last paragraph: where a turn ends, it says what came of it.
    static func lastParagraph(_ text: String) -> String {
        text.components(separatedBy: "\n\n").last { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            ?? text
    }

    /// "wartet seit 14:32" for a card that waits; a fixed time needs no timer to stay true.
    static func waitingSince(_ date: Date) -> String {
        String(localized: "seit \(date.formatted(date: .omitted, time: .shortened))", bundle: .main)
    }

    static func goalProgress(_ progress: Double) -> String {
        String(localized: "Ziel-Budget \(percent(100 * progress)) verbraucht", bundle: .main)
    }

    static func runtime(_ session: CanvasSessionInput) -> String {
        CanvasRuntimeText.modelLine(session)
    }

    static func identity(_ session: CanvasSessionInput) -> String {
        [session.provider.rawValue, runtime(session), session.account].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func delegation(_ delegation: CanvasDelegation) -> String {
        [delegation.branch ?? delegation.worktree, delegation.state.title].compactMap(\.self).joined(separator: " · ")
    }

    static func overlap(files: [String], sharesCheckout: Bool) -> String {
        sharesCheckout ? String(localized: "Gleicher Arbeitsbaum", bundle: .main)
            : String(localized: "Überschneidung: \(files.count) Dateien", bundle: .main)
    }

    /// Everything a sighted person reads on the card, in reading order.
    static func accessibilityLabel(
        _ session: CanvasSessionInput, delegation: CanvasDelegation?, overlaps: [String],
    ) -> String {
        var parts = [
            "\(session.project) · \(session.title)", statusTitle(session), identity(session),
        ]
        if let line = session.stateLine, line != statusTitle(session) {
            parts.insert(line, at: 2)
        }
        if let role = session.roleName, !role.isEmpty {
            parts.append(String(localized: "Rolle \(role)", bundle: .main))
        }
        if session.isSupervised {
            parts.append(String(localized: "vom Orchestrator betreut", bundle: .main))
        }
        if let goal = session.goal {
            parts.append(String(localized: "Ziel: \(goal)", bundle: .main))
        }
        parts += [session.quotaRemaining.map(quota), session.tokensUsed.map(tokens)].compactMap(\.self)
        if !session.subagents.isEmpty {
            let active = session.subagents.count(where: \.isActive)
            parts.append(String(localized: "\(session.subagents.count) Subagenten, \(active) aktiv", bundle: .main))
        }
        if let delegation {
            parts.append(String(localized: "Worker: \(Self.delegation(delegation))", bundle: .main))
        }
        return (parts + overlaps).joined(separator: ", ")
    }

    static func orchestratorStatus(_ orchestrator: CanvasOrchestrator) -> String {
        if orchestrator.isEvaluating {
            return String(localized: "bewertet", bundle: .main)
        }
        return orchestrator.isPaused ? String(localized: "pausiert", bundle: .main)
            : String(localized: "aktiv", bundle: .main)
    }
}

struct CanvasDetail: Equatable {
    enum Kind: Equatable {
        case question, goal, message, none
    }

    let kind: Kind
    let text: String

    var symbol: String? {
        switch kind {
        case .question: "questionmark.bubble.fill"
        case .goal: "target"
        case .message: "text.bubble"
        case .none: nil
        }
    }
}
