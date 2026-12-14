import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import DesignSystem
import Observation
import OrchestrationFeature
import SwiftUI

/// Live Codex protocol approvals observed on bound native connections, answered over the protocol (TC#270).
@MainActor
@Observable
final class CockpitCodexProtocolApprovals {
    static let shared = CockpitCodexProtocolApprovals()
    private(set) var pending: [SessionID: CodexNativePendingApproval] = [:]
    @ObservationIgnored var respond: (@MainActor (SessionID, CodexNativePendingApproval, Bool) async -> Bool)?

    func publish(_ next: [SessionID: CodexNativePendingApproval]) {
        guard next != pending else { return }
        pending = next
    }
}

/// One open permission banner per tile: Claude hook response file, live Codex app-server protocol
/// response, or a marked fallback notice when a Claude permission dialog lives only in the terminal.
/// Never types or presses terminal keys (TC#270).
struct ClaudePermissionBanner: View {
    let session: SessionID
    let title: String
    @State private var showsQuestion = false
    @Environment(\.orchestrationController) private var orchestration
    private var approvals: ClaudePermissionApprovals {
        .shared
    }

    private var codexApprovals: CockpitCodexProtocolApprovals {
        .shared
    }

    private var isTerminalOnlyClaudeFallback: Bool {
        ClaudeActivityMonitor.shared.blocked.contains(session)
            && PermissionDialog.isHeldOnlyInTerminal(sessionID: session)
    }

    var body: some View {
        if let request = approvals.pending[session] {
            CockpitSignalBand(
                role: .yourTurn,
                title: request.isQuestion ? String(localized: "Claude fragt", bundle: .main)
                    : request.isPlan ? "Plan-Freigabe" : "Freigabe nötig",
                detail: request.summary,
            ) {
                CockpitSignalBandAction(String(localized: "Ablehnen", bundle: .main)) {
                    respond(request, decision: .deny)
                }
                CockpitSignalBandAction(
                    request.isQuestion ? "Antworten …"
                        : request.isPlan ? "Plan freigeben" : String(localized: "Freigeben", bundle: .main),
                    isMain: true,
                ) {
                    if request.isQuestion {
                        showsQuestion = true
                    } else {
                        respond(request, decision: .allow)
                    }
                }
                .accessibilityIdentifier("claude-permission-allow-\(session.rawValue.uuidString)")
            }
            .help(request.summary)
            .padding(.horizontal, CockpitSpacing.small)
            .padding(.vertical, CockpitSpacing.xSmall)
            .cockpitSheet(isPresented: $showsQuestion) {
                ClaudePermissionQuestionSheet(session: session, request: request, respond: { decision, answers in
                    respond(request, decision: decision, answers: answers)
                }, close: { showsQuestion = false })
            }
        } else if let codex = codexApprovals.pending[session] {
            CockpitSignalBand(role: .yourTurn, title: "Freigabe nötig", detail: codex.summary) {
                CockpitSignalBandAction(String(localized: "Ablehnen", bundle: .main)) {
                    respondCodex(codex, allow: false)
                }
                CockpitSignalBandAction(String(localized: "Freigeben", bundle: .main), isMain: true) {
                    respondCodex(codex, allow: true)
                }
                .accessibilityIdentifier("codex-permission-allow-\(session.rawValue.uuidString)")
            }
            .help(codex.summary)
            .padding(.horizontal, CockpitSpacing.small)
            .padding(.vertical, CockpitSpacing.xSmall)
        } else if isTerminalOnlyClaudeFallback {
            CockpitSignalBand(
                role: .yourTurn, title: "Freigabe nur im Terminal",
                detail: PermissionDialog.terminalFallbackNotice,
            ) {}
                .padding(.horizontal, CockpitSpacing.small)
                .padding(.vertical, CockpitSpacing.xSmall)
        }
    }

    private func respondCodex(_ approval: CodexNativePendingApproval, allow: Bool) {
        let what = allow ? "freigegeben" : "abgelehnt"
        Task {
            guard await codexApprovals.respond?(session, approval, allow) == true else { return }
            await orchestration?.noteSessionEvent(
                "Codex-Protokollfreigabe aus der Kachel: \(approval.summary) \(what).",
                sessionID: session, sessionTitle: title, failed: false, reached: true, event: true,
            )
        }
    }

    @discardableResult
    private func respond(
        _ request: ClaudePermissionRequest, decision: ClaudePermissionRequest.Decision,
        answers: [String: String]? = nil,
    ) -> Bool {
        guard approvals.respond(request, for: session, decision: decision, answers: answers) else {
            return false
        }
        let what = decision == .allow ? "freigegeben" : "abgelehnt"
        Task {
            await orchestration?.noteSessionEvent(
                "Freigabe aus der Kachel: \(request.toolName) \(what).",
                sessionID: session, sessionTitle: title, failed: false, reached: true, event: true,
            )
        }
        return true
    }
}

private struct ClaudePermissionQuestionSheet: View {
    let session: SessionID
    let request: ClaudePermissionRequest
    let respond: (ClaudePermissionRequest.Decision, [String: String]?) -> Bool
    let close: () -> Void
    @State private var selections: [String: Set<String>] = [:]
    @State private var texts: [String: String] = [:]
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Claude fragt").font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
            Text("Die Antwort geht als Hook-Antwort an Claude; sie wird nicht in das Terminal getippt.")
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            ForEach(request.questions, id: \.question) { question in
                VStack(alignment: .leading, spacing: 6) {
                    if let header = question.header {
                        Text(header).font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                    }
                    Text(question.question).fixedSize(horizontal: false, vertical: true)
                    ForEach(question.options, id: \.self) { option in
                        Button {
                            choose(option, question: question)
                        } label: {
                            HStack {
                                Image(systemName: selected(option, question: question)
                                    ? "checkmark.square.fill" : "square")
                                Text(option)
                                Spacer()
                            }
                        }
                        .buttonStyle(CockpitRowButtonStyle())
                    }
                    TextField("Eigene Antwort", text: binding(for: question))
                        .textFieldStyle(.roundedBorder)
                }
                Divider()
            }
            if failed {
                Text("Die Antwort konnte nicht geschrieben werden. Bitte im Terminal antworten.")
                    .font(.caption).foregroundStyle(CockpitSignal.actionText)
            }
            HStack {
                Spacer()
                Button("Abbrechen", action: close)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Ablehnen") {
                    guard respond(.deny, nil) else { failed = true; return }
                    close()
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button("Antworten") { submit() }
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isComplete)
            }
        }
        .padding(20)
        .frame(minWidth: 460)
    }

    private var isComplete: Bool {
        request.questions.allSatisfy { question in
            !(texts[question.question] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !(selections[question.question] ?? []).isEmpty
        }
    }

    private func selected(_ option: String, question: ClaudePermissionRequest.Question) -> Bool {
        selections[question.question]?.contains(option) == true
    }

    private func choose(_ option: String, question: ClaudePermissionRequest.Question) {
        var chosen = selections[question.question] ?? []
        if question.multiSelect {
            if chosen.contains(option) {
                chosen.remove(option)
            } else {
                chosen.insert(option)
            }
        } else {
            chosen = chosen == [option] ? [] : [option]
            texts[question.question] = ""
        }
        selections[question.question] = chosen
    }

    private func binding(for question: ClaudePermissionRequest.Question) -> Binding<String> {
        Binding(
            get: { texts[question.question] ?? "" },
            set: {
                texts[question.question] = $0
                if !$0.isEmpty {
                    selections[question.question] = []
                }
            },
        )
    }

    private func submit() {
        var answers: [String: String] = [:]
        for question in request.questions {
            let typed = (texts[question.question] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = (selections[question.question] ?? []).sorted()
            answers[question.question] = typed.isEmpty ? chosen.joined(separator: ", ") : typed
        }
        guard respond(.allow, answers) else { failed = true; return }
        close()
    }
}
