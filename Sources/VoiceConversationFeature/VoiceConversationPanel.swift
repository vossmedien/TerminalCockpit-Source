import SwiftUI
import VoiceConversationAPI

public struct VoiceConversationTarget: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public init(id: UUID, name: String) {
        self.id = id; self.name = name
    }
}

/// Shared native presentation; credential access and backend routing are composed by each app.
public struct VoiceConversationPanel: View {
    @Bindable private var controller: VoiceConversationController
    private let targets: [VoiceConversationTarget]
    private let credentialAvailable: @MainActor () async throws -> Bool
    private let saveCredential: (@MainActor (String) async throws -> Bool)?
    private let manageCredentials: (@MainActor () -> Void)?
    private let dismiss: @MainActor () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasCredential = false
    @State private var showsAccess = true
    @State private var credentialError: String?

    public init(
        controller: VoiceConversationController, targets: [VoiceConversationTarget],
        credentialAvailable: @escaping @MainActor () async throws -> Bool,
        saveCredential: (@MainActor (String) async throws -> Bool)? = nil,
        manageCredentials: (@MainActor () -> Void)? = nil, dismiss: @escaping @MainActor () -> Void,
    ) {
        self.controller = controller
        self.targets = targets
        self.credentialAvailable = credentialAvailable
        self.saveCredential = saveCredential
        self.manageCredentials = manageCredentials
        self.dismiss = dismiss
    }

    public var body: some View {
        VStack(spacing: 0) {
            header.padding()
            Divider()
            VStack(spacing: 12) {
                VoiceConversationStatus(controller: controller, compact: !controller.record.messages.isEmpty)
                if let notice = controller.outputNotice {
                    Label(notice, systemImage: "speaker.slash")
                        .font(.callout).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                access
            }
            .padding(.horizontal).padding(.vertical, 12)
            Divider()
            VoiceConversationTranscript(messages: controller.record.messages, liveID: controller.liveMessageID)
            if controller.usageSeconds > 0 {
                let finalization = controller.usageFinal ? "abschließend bestätigt" : "Bestätigung ausstehend"
                Text(
                    "Sprachverbindung: \(Int(controller.usageSeconds)) s · \(finalization)",
                )
                .font(.caption).foregroundStyle(.secondary).padding(.bottom, 6)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VoiceConversationControls(controller: controller, hasCredential: hasCredential)
        }
        .background(.background)
        .task { updateTargetName() }
        .task(id: scenePhase) { await refreshCentralCredentialStatus() }
        .onChange(of: hasCredential) { _, configured in
            if configured {
                showsAccess = false
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                Task { await controller.stop() }
            }
        }
        .onDisappear { Task { await controller.stop() } }
    }

    private var access: some View {
        DisclosureGroup(isExpanded: $showsAccess) {
            if let manageCredentials {
                Button(String(localized: "API-Konten verwalten", bundle: .main), action: manageCredentials)
                    .padding(.top, 12).disabled(controller.isActive)
                if let credentialError {
                    Text(credentialError).font(.caption).foregroundStyle(.red)
                }
            } else if let saveCredential {
                VoiceCredentialSettings(
                    isConfigured: $hasCredential, available: credentialAvailable, save: saveCredential,
                ).padding(.top, 12).disabled(controller.isActive)
            }
            Text(
                "Audio und Gesprächskontext werden an OpenAI übertragen. "
                    + "KI-Stimme · nutzungsabhängige API-Kosten. "
                    + "Aufnahmen werden hier nicht gespeichert.",
            )
            .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
        } label: {
            Label(
                hasCredential ? "Zugang hinterlegt · Datenschutz" : "OpenAI-Zugang einrichten",
                systemImage: "key",
            )
            .font(.subheadline)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Gespräch", systemImage: "waveform").font(.title2.bold())
                Spacer()
                Button("Schließen", systemImage: "xmark") { Task { await controller.stop(); dismiss() } }
                    .labelStyle(.iconOnly).buttonStyle(.plain).frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Gespräch beenden und schließen")
            }
            Picker("Gesprächsziel", selection: $controller.targetSessionID) {
                Text("Orchestrator").tag(UUID?.none)
                ForEach(targets) { target in Text(target.name).tag(Optional(target.id)) }
                if let id = controller.targetSessionID, !targets.contains(where: { $0.id == id }) {
                    Text("\(controller.targetName) (nicht verfügbar)").tag(Optional(id))
                }
            }
            .disabled(controller.isActive || controller.pendingCount > 0)
            .onChange(of: controller.targetSessionID) { _, _ in updateTargetName() }
            // The apps list running sessions only; a target missing from that list for ten seconds,
            // outside a conversation, has ended. A list that flickers during a sync drops nothing.
            .task(id: "\(targets.map(\.id))|\(controller.isActive)|\(controller.pendingCount)") {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                controller.dropTarget(unlessIn: Set(targets.map(\.id)))
            }
            if controller.isActive {
                Text("Für einen Zielwechsel zuerst das Gespräch beenden.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func refreshCentralCredentialStatus() async {
        guard manageCredentials != nil, scenePhase == .active else { return }
        do {
            let available = try await credentialAvailable()
            try Task.checkCancellation()
            hasCredential = available
            credentialError = nil
        } catch {
            guard !Task.isCancelled else { return }
            credentialError = String(
                localized: "Zugangsstatus nicht bestätigt. Bitte im Accountdialog prüfen.",
                bundle: .main,
            )
        }
    }

    private func updateTargetName() {
        if let id = controller.targetSessionID {
            if let target = targets.first(where: { $0.id == id }) {
                controller.targetName = target.name
            }
        } else {
            controller.targetName = "Orchestrator"
        }
    }
}
