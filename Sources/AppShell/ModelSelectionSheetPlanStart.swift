import CoreDomain
import DesignSystem
import SwiftUI

extension ModelSelectionSheet {
    static func taskFirstInitialProvider(for request: PendingModelSelection) -> SessionProvider {
        if CockpitLastSessionSettings.load(for: request.session.projectID)?.isClaude == true,
           !ClaudeAccountsController.shared.accounts.isEmpty {
            return .claude
        }
        if request.deepSeekAccountIDs.contains(request.accountID) {
            return .deepSeek
        }
        if request.availableAccounts.contains(where: {
            !request.deepSeekAccountIDs.contains($0.id) && !request.xAIAccountIDs.contains($0.id)
        }) {
            return .openAI
        }
        if !ClaudeAccountsController.shared.accounts.isEmpty {
            return .claude
        }
        if !request.deepSeekAccountIDs.isEmpty {
            return .deepSeek
        }
        return .openAI
    }

    func syncAgentModeForProvider() {
        let support = RuntimeProviderDescriptor.agentModeSupport(for: sessionRuntimeProvider)
        if !support.supportedModes.contains(agentMode) {
            agentMode = .standard
        }
        if !support.supportsSkipInterview {
            skipInterview = false
        }
    }

    func syncPlanStartForAgentMode(_ newMode: NativeAgentMode) {
        if newMode == .plan, planStart != .plan {
            planStart = .plan
        } else if newMode != .plan, planStart == .plan {
            planStart = .automatic
        }
    }

    var sessionRuntimeProvider: RuntimeProviderID {
        switch provider {
        case .openAI: .codex
        case .claude: .claude
        case .googleAI: .antigravity
        case .deepSeek: .deepSeek
        case .xAI: .xAI
        }
    }

    var availableAgentModes: [NativeAgentMode] {
        if isTaskFirst, automaticProvider {
            return NativeAgentMode.allCases
        }
        return RuntimeProviderDescriptor.agentModeSupport(for: sessionRuntimeProvider).supportedModes
    }

    var supportsSkipInterviewToggle: Bool {
        guard agentMode == .teamwork else { return false }
        if isTaskFirst, automaticProvider {
            return taskFirstProviders.contains(.googleAI)
        }
        return RuntimeProviderDescriptor.agentModeSupport(for: sessionRuntimeProvider).supportsSkipInterview
    }

    /// Mode selector (`Standard`, `Plan`, `Teamwork`, `Goal`) and optional `[skip-interview]` toggle.
    var agentModeControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Modus", selection: $agentMode) {
                ForEach(availableAgentModes, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            if supportsSkipInterviewToggle {
                Toggle("Interview überspringen [skip-interview]", isOn: $skipInterview)
                    .font(.callout)
            }
            Text(agentModeHint).font(.caption).foregroundStyle(CockpitSignal.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var agentModeHint: LocalizedStringKey {
        switch agentMode {
        case .standard: "Startet im normalen Arbeitsmodus ohne Modus-Präfix."
        case .plan: "Erstellt zuerst einen Plan im nativen Plan-Modus des Anbieters."
        case .teamwork: "Startet Teamwork / Agent-Teams (optional ohne Rückfragen-Interview)."
        case .goal: "Startet mit einem aktiven Ziel (/goal oder natives Goal)."
        }
    }

    /// "Mit Plan beginnen": every task-first provider starts in its native plan mode
    /// (`CockpitPlanStart`); "Automatisch" leaves it to Jev's start verdict.
    var planStartPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Mit Plan beginnen", selection: $planStart) {
                Text("Automatisch").tag(SessionPlanStart.automatic)
                Text("Ja").tag(SessionPlanStart.plan)
                Text("Nein").tag(SessionPlanStart.direct)
            }
            .pickerStyle(.segmented)
            Text(planStartHint).font(.caption).foregroundStyle(CockpitSignal.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var planStartHint: LocalizedStringKey {
        switch planStart {
        case .automatic: "Jev entscheidet nach Größe und Risiko der Aufgabe; ohne Jev beginnt sie ohne Plan."
        case .plan: "Die Session legt zuerst einen Plan vor und ändert erst nach der Freigabe etwas."
        case .direct: "Die Session beginnt sofort mit der Arbeit."
        }
    }

    @ViewBuilder var taskDictationControl: some View {
        if voice?.target == .newSessionDraft(request.id), voice?.phase == .recording {
            Button("Diktat übernehmen", systemImage: "stop.circle") { voice?.stop(deliveryAction: .insert) }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
        } else if voice?.target == .newSessionDraft(request.id), voice?.isCapturing == true {
            ProgressView("Diktat wird verarbeitet …").controlSize(.small)
        } else {
            Button("Aufgabe diktieren", systemImage: "mic") { dictateTask?() }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .disabled(taskBusy || taskUncertain || voice?.isAvailable != true
                    || (voice?.phase != .idle && voice?.target != .newSessionDraft(request.id)))
        }
    }
}
