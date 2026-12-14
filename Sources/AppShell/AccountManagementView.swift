import AccountFeature
import AppKit
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import SwiftUI

struct AccountManagementView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Bindable var controller: AccountManagementController
    @Binding var requestedSystemCheckID: AccountID?
    let loadModels: (AccountID) async -> [RuntimeModelChoice]
    var readCapabilities: RuntimeCapabilitiesController.Reader?
    /// The workspace's bound sessions and their move before a removal (TC#102); nil lists none.
    var removalContext: AccountRemovalContext?
    @State var newAlias = ""
    @State private var editedAccount: ManagedAccountProfile?
    @State private var editedAlias = ""
    @State private var removal: AccountRemovalCandidate?
    @State var showsDeepSeekSetup = false
    @State var showsXAISetup = false
    @State var showsLocalConnection = false
    /// The window's last size, restored on the next opening; the user resizes it at its edges.
    @AppStorage("accounts.window.width") private var storedWidth = 860.0
    @AppStorage("accounts.window.height") private var storedHeight = 760.0
    @State private var resizePersistTask: Task<Void, Never>?
    @State private var pendingSize: CGSize?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let notice = controller.notice {
                AccountNoticeBanner(
                    text: notice, failed: controller.noticeFailed, at: controller.noticeAt,
                    dismiss: { controller.notice = nil },
                )
            }
            accountList
            Divider()
            addAccountBar
        }
        .frame(
            minWidth: 620, idealWidth: storedWidth, maxWidth: .infinity,
            minHeight: 500, idealHeight: storedHeight, maxHeight: .infinity,
        )
        .onGeometryChange(for: CGSize.self, of: \.size) { size in
            scheduleSizePersistence(size)
        }
        .presentationSizing(.fitted)
        .overlay {
            if controller.isWorking {
                ProgressView().controlSize(.large)
            }
        }
        .alert(String(localized: "Account umbenennen", bundle: .main), isPresented: renameBinding) {
            TextField("Alias", text: $editedAlias)
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { editedAccount = nil }
            Button(String(localized: "Sichern", bundle: .main)) { renameEditedAccount() }
        }
        .cockpitSheet(item: $removal) { candidate in
            AccountRemovalSheet(candidate: candidate, context: removalContext)
        }
        .confirmationDialog(
            String(localized: "Bestehendes Codex-Home verbinden?", bundle: .main),
            isPresented: $showsLocalConnection,
            titleVisibility: .visible,
        ) {
            Button(String(localized: "Verbinden", bundle: .main)) {
                Task { _ = await controller.connectExistingLocal() }
            }
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) {}
        } message: {
            Text(String(
                localized: "Cockpit liest lokale Threads und Goals. Die Anmeldung bleibt dort.",
                bundle: .main,
            ))
        }
        .cockpitSheet(item: loginBinding) { login in
            AccountLoginSheet(login: login, cancel: cancelLogin)
                .onAppear { openBrowserIfNeeded(login.challenge) }
        }
        .cockpitSheet(isPresented: systemCheckBinding) {
            AccountDoctorSheet(controller: controller, readCapabilities: readCapabilities)
        }
        .cockpitSheet(isPresented: $showsDeepSeekSetup) {
            DeepSeekAccountSheet(save: controller.addDeepSeek, errorMessage: { controller.notice })
        }
        .cockpitSheet(isPresented: $showsXAISetup) {
            XAIAccountSheet(
                loadModels: controller.xAIModels,
                save: controller.addXAI,
                errorMessage: { controller.notice },
            )
        }
        .task(id: requestedSystemCheckID) {
            guard let requestedSystemCheckID else { return }
            controller.presentSystemCheck(id: requestedSystemCheckID)
            self.requestedSystemCheckID = nil
        }
        .onDisappear {
            flushPendingSizePersistence()
            requestedSystemCheckID = nil
            controller.dismissSystemCheck()
        }
        .onExitCommand { dismiss() }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Accounts").font(.cockpitSignal(.title2))
                Text(String(localized: "Konten, Worker und API-Zugänge an einem Ort.", bundle: .main))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(String(localized: "Fertig", bundle: .main)) {
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .accessibilityHint(String(localized: "Schließt die Accountverwaltung", bundle: .main))
        }
        .padding(20)
    }

    private var accountList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Label(String(localized: "OpenAI und DeepSeek (Codex)", bundle: .main), systemImage: "terminal")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                    .padding(.top, 8).padding(.bottom, 6)
                ForEach(controller.accounts) { account in
                    VStack(alignment: .leading, spacing: 4) {
                        AccountProfileRow(
                            account: account,
                            refresh: { checkStatus(account.id) },
                            facts: AccountStatusChecks.facts(
                                account.id, remaining: CockpitAccountWorkReserve.remaining(
                                    CockpitUsageBridge.shared.controller?.state(for: account.id),
                                ), reserve: nil,
                            ),
                            browserLogin: { Task { await controller.startBrowserLogin(id: account.id) } },
                            deviceLogin: { Task { await controller.startDeviceCodeLogin(id: account.id) } },
                            systemCheck: { controller.presentSystemCheck(id: account.id) },
                            rename: { beginRename(account) },
                            logout: { Task { await controller.logout(id: account.id) } },
                            remove: { removal = removalCandidate(account) },
                        )
                        AccountWorkReserveEditor(account: account, controller: controller)
                    }
                    .accountCard()
                    .padding(.bottom, 8)
                }
                ClaudeAccountsSection(requestRemoval: { removal = $0 })
                OpenCodeAccountsSection().id("accounts.opencode")
                AntigravityAccountsSection(requestRemoval: { removal = $0 }).id("accounts.antigravity")
                ProviderBudgetAccountsSection()
                AccountFallbackGroupsEditor(
                    accounts: controller.accounts, loadModels: loadModels,
                    setCodexReserve: { await controller.setWorkReserve(id: $0, remainingPercent: $1) },
                )
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
        .accessibilityLabel(String(localized: "Accountprofile", bundle: .main))
    }
}

private extension AccountManagementView {
    var renameBinding: Binding<Bool> {
        Binding(get: { editedAccount != nil }, set: {
            if !$0 {
                editedAccount = nil
            }
        })
    }

    var loginBinding: Binding<ActiveAccountLogin?> {
        Binding(get: { controller.activeLogin }, set: { _ in })
    }

    var systemCheckBinding: Binding<Bool> {
        Binding(
            get: { controller.activeSystemCheck != nil },
            set: { isPresented in
                if !isPresented {
                    controller.dismissSystemCheck()
                }
            },
        )
    }

    var trimmedNewAlias: String {
        newAlias.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A Codex profile's removal; its bound sessions show in the sheet first (TC#102).
    func removalCandidate(_ account: ManagedAccountProfile) -> AccountRemovalCandidate {
        let local = account.homeKind == .existingLocal
        let deepSeek = Set(controller.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        return AccountRemovalCandidate(
            id: account.id, alias: account.alias,
            provider: RuntimeProviderCatalog.provider(of: account.id, deepSeekAccountIDs: deepSeek),
            detail: removalMessage(local: local),
            removeTitle: local
                ? String(localized: "Verbindung entfernen", bundle: .main)
                : String(localized: "Profil in den Papierkorb", bundle: .main),
            remove: { await controller.remove(id: account.id) },
        )
    }

    func removalMessage(local: Bool) -> String {
        local
            ? String(
                localized: "Nur die Cockpit-Verbindung wird entfernt. Das lokale Codex-Home bleibt bestehen.",
                bundle: .main,
            )
            : String(
                localized: "Das isolierte Codex-Home kommt in den Papierkorb. Sessions bleiben erhalten.",
                bundle: .main,
            )
    }

    func checkStatus(_ id: AccountID) {
        Task {
            await AccountFeedback.shared.run(AccountFeedback.accountKey(id)) {
                await AccountStatusChecks.codex(id, controller: controller)
            }
        }
    }

    func beginRename(_ account: ManagedAccountProfile) {
        editedAccount = account
        editedAlias = account.alias
    }

    func renameEditedAccount() {
        guard let account = editedAccount else { return }
        let alias = editedAlias
        editedAccount = nil
        Task { _ = await controller.rename(id: account.id, alias: alias) }
    }

    func cancelLogin() {
        Task { await controller.cancelLogin() }
    }

    func openBrowserIfNeeded(_ challenge: CodexAccountLoginChallenge) {
        switch challenge {
        case let .browser(_, authorizationURL): openURL(authorizationURL)
        case .deviceCode: break
        }
    }

    func scheduleSizePersistence(_ size: CGSize) {
        let clamped = CGSize(width: max(620, size.width.rounded()), height: max(500, size.height.rounded()))
        guard clamped.width != storedWidth || clamped.height != storedHeight else {
            resizePersistTask?.cancel()
            resizePersistTask = nil
            pendingSize = nil
            return
        }
        pendingSize = clamped
        resizePersistTask?.cancel()
        resizePersistTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            flushPendingSizePersistence()
        }
    }

    func flushPendingSizePersistence() {
        resizePersistTask?.cancel()
        resizePersistTask = nil
        guard let pendingSize else { return }
        self.pendingSize = nil
        storedWidth = pendingSize.width
        storedHeight = pendingSize.height
    }
}

extension AccountManagementView {
    func addAccount() {
        let alias = trimmedNewAlias
        guard !alias.isEmpty else { return }
        Task {
            if await controller.add(alias: alias) {
                newAlias = ""
            }
        }
    }
}
