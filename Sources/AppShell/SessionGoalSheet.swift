import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// One bound session, one editable draft. Provider/account changes happen in their existing controls.
struct SessionGoalSheet: View {
    let request: SessionGoalRequest
    let voice: VoiceInputController
    let load: () async throws -> SessionGoalSnapshot
    let apply: (SessionGoalAction, String, SessionGoalSnapshot) async throws -> SessionGoalSnapshot
    let dictate: () -> Void
    let canApply: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: SessionGoalSnapshot?
    @State private var draft = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.large) {
            Text(snapshot?.state == .absent ? String(localized: "Ziel formulieren", bundle: .main)
                : String(localized: "Session-Ziel", bundle: .main)).font(.cockpitSignal(.title2))
            Text("\(request.session.project) · \(request.session.session) · \(request.session.account)")
                .foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
            if let snapshot {
                CockpitSignalBadge(
                    snapshot.state.title, systemImage: snapshot.state.action.symbol, role: snapshot.state.role,
                )
                if snapshot.state == .absent {
                    editor
                } else if let objective = snapshot.objective {
                    ScrollView {
                        Text(objective).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(CockpitSpacing.medium)
                    }
                    .frame(minHeight: 120, maxHeight: .infinity).textSelection(.enabled)
                    .cockpitSignalSurface(radius: CockpitRadius.panel)
                }
                if request.session.isClaudeSession {
                    Text(
                        "Claude bewahrt die Zielbedingung. Fortsetzen beginnt eine neue native Zielmessung.",
                    )
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
            }
            if !canApply {
                Text("Session ist nicht gestartet. Starte sie zuerst in der Sessionansicht.")
                    .font(.callout).foregroundStyle(CockpitSignal.secondary)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(CockpitSignal.actionText)
            }
            if busy {
                ProgressView("Zielzustand wird geprüft …")
            }
            actions
        }
        .padding(20)
        .cockpitResizableSheet(minWidth: 460, idealWidth: 620, minHeight: 340, idealHeight: 460)
        .task { await refresh(performsRequestedAction: true) }
        .onChange(of: voice.phase) { _, _ in
            guard let text = voice.consumeGoalTranscript(for: request.session.id) else { return }
            draft += draft.isEmpty ? text : "\n" + text
        }
        .onDisappear {
            if ownsDictation {
                voice.cancel()
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            TextEditor(text: $draft).frame(minHeight: 130, maxHeight: .infinity).cockpitSignalTextField()
                .accessibilityLabel("Zielentwurf")
                .disabled(busy)
            HStack {
                dictationControl
                Spacer()
                if request.session.isClaudeSession {
                    Text("\(draft.count) / \(CockpitClaudeGoals.maximumConditionLength) Zeichen")
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
            }
            if ownsDictation, !voice.partialTranscript.isEmpty {
                Text(voice.partialTranscript).font(.callout).foregroundStyle(CockpitSignal.secondary)
            }
            if ownsDictation, let failure = voice.failureMessage {
                Text(failure).font(.callout).foregroundStyle(CockpitSignal.actionText)
            }
        }
    }

    @ViewBuilder private var dictationControl: some View {
        if ownsDictation, voice.phase == .recording {
            Button("Diktat übernehmen", systemImage: "stop.circle") { voice.stop(deliveryAction: .insert) }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
        } else if ownsDictation, voice.isCapturing {
            ProgressView("Diktat wird verarbeitet …")
        } else {
            Button("Ziel diktieren", systemImage: "mic", action: dictate)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .disabled(!voice.isAvailable || busy || (voice.phase != .idle && !ownsDictation))
        }
    }

    private var actions: some View {
        HStack(spacing: CockpitSpacing.small) {
            Button("Erneut prüfen") { Task { await refresh(performsRequestedAction: false) } }.disabled(busy)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Spacer()
            Button(snapshot?.state == .absent ? String(localized: "Abbrechen", bundle: .main)
                : String(localized: "Schließen", bundle: .main)) { dismiss() }.disabled(busy)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            if let snapshot, snapshot.state.action != .inspect {
                let action = snapshot.state.action
                Button(action == .formulate ? String(localized: "Ziel starten", bundle: .main) : action.title) {
                    Task { await perform(action, expected: snapshot) }
                }
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(!canApply || busy || (action == .formulate && !validDraft) ||
                    (ownsDictation && voice.isCapturing))
            }
        }
    }

    private var ownsDictation: Bool {
        voice.target == .goalDraft(request.session.id)
    }

    private var validDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!request.session.isClaudeSession || draft.count <= CockpitClaudeGoals.maximumConditionLength)
    }

    private func refresh(performsRequestedAction: Bool) async {
        busy = true; error = nil
        do {
            let current = try await load()
            snapshot = current
            busy = false
            if performsRequestedAction, request.action == .pause || request.action == .resume {
                guard request.expected.map({ current.sameGoal(as: $0) }) ?? true,
                      current.state.supports(request.action, isClaude: request.session.isClaudeSession) else { return }
                await perform(request.action, expected: current)
            }
        } catch { self.error = error.localizedDescription; snapshot = nil; busy = false }
    }

    private func perform(_ action: SessionGoalAction, expected: SessionGoalSnapshot) async {
        busy = true; error = nil
        do {
            snapshot = try await apply(action, draft, expected)
        } catch {
            self.error = error.localizedDescription
            snapshot = await (try? load()) ?? snapshot
        }
        busy = false
    }
}
