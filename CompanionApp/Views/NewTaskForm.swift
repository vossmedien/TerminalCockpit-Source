import CompanionAPI
import SwiftUI
import UIKit

/// A new task inside the writing sheet. The Mac resolves the advertised project again before it
/// creates a native session and treats `commandID` as the only launch identity.
struct NewTaskForm: View {
    private enum Provider: String, CaseIterable, Identifiable {
        case codex, claude, deepseek, opencode, antigravity

        var id: String {
            rawValue
        }

        var title: String {
            switch self {
            case .codex: "Codex"
            case .claude: "Claude"
            case .deepseek: "DeepSeek"
            case .opencode: "OpenCode"
            case .antigravity: "Antigravity"
            }
        }
    }

    /// The last project a task went to; the first thing a repeat needs.
    private static let lastProjectKey = "companion.newTask.project"

    @Binding var draft: String
    /// The sheet takes the project's colour.
    @Binding var projectName: String?
    @Binding var busy: Bool
    let fill: Color
    let foreground: Color
    /// The project of the bar's recipient, when it can start a session.
    let preferred: UUID?
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(\.dismiss) private var dismiss
    @State private var selectedProjectID: UUID?
    @State private var provider: Provider = .codex
    @State private var selectedAccountID: UUID?
    @State private var showsOptions = false
    @State private var submittedCommand: CompanionCommand?
    @State private var dictation = DictationFinish()
    @FocusState private var isWriting: Bool

    private var projects: [CompanionSessionProject] {
        sync.orchestrator?.newSessionProjects ?? []
    }

    private var project: CompanionSessionProject? {
        projects.first { $0.id == selectedProjectID }
    }

    private var delivery: TrackedDelivery? {
        guard let requestID = submittedCommand?.newSessionRequestID else { return nil }
        return commands.deliveries.last {
            $0.command.action == .startSession && $0.command.newSessionRequestID == requestID
        }
    }

    private var canSend: Bool {
        project != nil && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !busy && submittedCommand == nil
            && selectedAccountIsAvailable && sync.heartbeat?.accessLevel == .steer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Neue Aufgabe in").font(.signal(.subheadline, .heavy))
                Text(verbatim: project?.name ?? String(localized: "Projekt wählen"))
                    .font(.signal(.title)).lineLimit(1).minimumScaleFactor(0.5)
            }
            .accessibilityElement(children: .combine)
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text("Was soll erledigt werden?").font(.title3.weight(.medium)).opacity(0.62)
                        .padding(.top, 8).padding(.leading, 5).accessibilityHidden(true)
                }
                TextEditor(text: $draft)
                    .font(.title3.weight(.medium)).scrollContentBackground(.hidden)
                    .focused($isWriting)
                    .disabled(busy || submittedCommand != nil)
                    .accessibilityLabel("Aufgabe für die neue Session")
                    .accessibilityIdentifier("newTask.editor")
            }
            projectChips
            options
            notices
            HStack(spacing: 8) {
                DictationButton(text: $draft, foreground: foreground, finish: dictation)
                Spacer(minLength: 0)
                if submittedCommand == nil {
                    sendButton
                } else {
                    Button("Schließen") { dismiss() }.font(.body.weight(.semibold)).frame(minHeight: 44)
                        .disabled(busy)
                }
            }
        }
        .onAppear(perform: chooseInitialProject)
        .onChange(of: selectedProjectID) { _, _ in
            projectName = project?.name
            normalizeSelection()
        }
        .onChange(of: project?.accounts ?? []) { _, _ in normalizeSelection() }
        .onDisappear { projectName = nil }
    }

    private var sendButton: some View {
        Button { Task { await send() } } label: {
            HStack(spacing: 8) {
                Text("Senden").font(.signal(.body, .heavy))
                Image(systemName: "arrow.up").font(.subheadline.weight(.heavy))
            }
            .foregroundStyle(fill).padding(.horizontal, 20).frame(minHeight: 48)
            .background(Capsule().fill(foreground))
        }
        .buttonStyle(.plain).disabled(!canSend).opacity(canSend ? 1 : 0.45)
        .accessibilityLabel("Aufgabe abschicken")
        .accessibilityIdentifier("newTask.send")
    }

    private var projectChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(projects) { candidate in
                    let isSelected = candidate.id == selectedProjectID
                    Button { selectedProjectID = candidate.id } label: {
                        Text(verbatim: candidate.name).font(.signal(.subheadline, .heavy)).lineLimit(1)
                            .foregroundStyle(isSelected ? fill : foreground)
                            .padding(.horizontal, 14).frame(minHeight: 44)
                            .background(Capsule().fill(isSelected ? foreground : foreground.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("newTask.project." + candidate.name)
                }
            }
        }
        .scrollClipDisabled()
        .disabled(submittedCommand != nil)
    }

    private var options: some View {
        DisclosureGroup("Mehr Optionen", isExpanded: $showsOptions) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Anbieter", selection: $provider) {
                    ForEach(availableProviders) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(submittedCommand != nil)
                .onChange(of: provider) { _, _ in selectFirstAccountIfNeeded() }
                if !accounts.isEmpty {
                    Picker("Account", selection: $selectedAccountID) {
                        ForEach(accounts) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .pickerStyle(.menu)
                    .disabled(submittedCommand != nil)
                    .accessibilityIdentifier("new-session.account")
                }
                if let project {
                    Text(project.path).font(.caption).textSelection(.enabled)
                }
                Text("Der Orchestrator wählt Modell und Denkstufe innerhalb des Anbieters.").font(.caption)
            }
            .padding(.top, 6)
        }
        .font(.subheadline.weight(.semibold))
    }

    @ViewBuilder private var notices: some View {
        if sync.orchestrator?.newSessionProjects == nil {
            Text("Der Mac hat den neuen Sessionstart noch nicht bereitgestellt.").font(.subheadline.weight(.semibold))
        } else if sync.heartbeat?.accessLevel != .steer {
            Text("Neue Sessions benötigen die Steuerfreigabe am Mac.").font(.subheadline.weight(.semibold))
        }
        if let delivery {
            VStack(alignment: .leading, spacing: 6) {
                SessionDeliveryStatus(state: commands.state(of: delivery))
                if let detail = delivery.verdict?.detail {
                    Text(detail).font(.callout).foregroundStyle(Theme.paper).textSelection(.enabled)
                }
                if commands.canRetry(delivery) {
                    Button("Erneut senden") { Task { await commands.retryDelivery(delivery.id) } }
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        if let error = commands.sendError ?? commands.deliveryStorageError {
            Text(error).font(.callout.weight(.semibold))
        }
    }

    private func send() async {
        guard canSend, let project else { return }
        busy = true
        isWriting = false
        defer { busy = false }
        await dictation()
        var command = CompanionCommand(action: .startSession, text: draft, deviceName: UIDevice.current.name)
        command.newSessionProject = project
        command.newSessionProvider = provider.rawValue
        command.newSessionAccountID = selectedAccountID
        command.newSessionRequestID = command.commandID
        submittedCommand = command
        UserDefaults.standard.set(project.id.uuidString, forKey: Self.lastProjectKey)
        _ = await commands.send(command, label: "Neue Session in " + project.name)
        if commands.deliveries.contains(where: { $0.id == command.commandID }) {
            draft = ""
        } else {
            submittedCommand = nil
        }
    }
}

private extension NewTaskForm {
    var accounts: [CompanionSessionAccount] {
        project?.accounts.filter { $0.provider == provider.rawValue } ?? []
    }

    private var availableProviders: [Provider] {
        guard let project, !project.accounts.isEmpty else { return Provider.allCases }
        return Provider.allCases.filter { candidate in
            project.accounts.contains { $0.provider == candidate.rawValue }
        }
    }

    var selectedAccountIsAvailable: Bool {
        guard availableProviders.contains(provider) else { return false }
        return selectedAccountID.map { id in accounts.contains { $0.id == id } } ?? accounts.isEmpty
    }

    func selectFirstAccountIfNeeded() {
        guard !accounts.contains(where: { $0.id == selectedAccountID }) else { return }
        selectedAccountID = accounts.first?.id
    }

    func normalizeSelection() {
        if let firstProvider = availableProviders.first, !availableProviders.contains(provider) {
            provider = firstProvider
        }
        selectFirstAccountIfNeeded()
    }

    /// Last used project, otherwise the bar's project, otherwise the only one there is.
    func chooseInitialProject() {
        let last = UserDefaults.standard.string(forKey: Self.lastProjectKey).flatMap(UUID.init(uuidString:))
        let candidates = [last, preferred, projects.count == 1 ? projects.first?.id : nil].compactMap(\.self)
        selectedProjectID = selectedProjectID ?? candidates.first { id in projects.contains { $0.id == id } }
        projectName = project?.name
        normalizeSelection()
        isWriting = true
    }
}
