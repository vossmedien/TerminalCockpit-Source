import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

/// An account the user asked to remove, with the removal its own list performs.
struct AccountRemovalCandidate: Identifiable {
    let id: AccountID
    let alias: String
    let provider: RuntimeProviderID
    /// What removing does to the account's files, as its list says it.
    let detail: String
    let removeTitle: String
    let remove: @MainActor () async -> Void
}

struct AccountRemovalTarget: Identifiable, Hashable {
    let id: AccountID
    let name: String
}

struct AccountRemovalMoveResult: Equatable {
    let switched: Int
    let total: Int
    let lines: [String]
}

/// What the window needs from the workspace: the sessions bound to an account, the accounts they can
/// move to, and the move itself through the ordinary runtime switch (TC#102).
struct AccountRemovalContext {
    let bound: @MainActor (AccountID) -> [CockpitOrphanedAccountSessions.Entry]
    let targets: @MainActor (RuntimeProviderID, AccountID) -> [AccountRemovalTarget]
    let move: @MainActor ([SessionID], RuntimeProviderID, AccountID) async -> AccountRemovalMoveResult
    /// A running session at a removed account can neither resume nor switch after a restart, so it
    /// blocks removing without a switch.
    let running: @MainActor (SessionID) -> Bool
}

/// Removing an account names the sessions and leads bound to it and offers to move them first; it
/// removes the account only once every one of them runs elsewhere, or when the user removes it anyway.
struct AccountRemovalSheet: View {
    @Environment(\.dismiss) private var dismiss
    let candidate: AccountRemovalCandidate
    let context: AccountRemovalContext?
    @State private var target: AccountID?
    @State private var isWorking = false
    @State private var result: AccountRemovalMoveResult?

    var body: some View {
        let entries = context?.bound(candidate.id) ?? []
        let targets = context?.targets(candidate.provider, candidate.id) ?? []
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "„\(candidate.alias)“ entfernen?", bundle: .main))
                .font(.cockpitSignal(.title3))
            Text(summary(entries)).foregroundStyle(CockpitSignal.secondary).fixedSize(horizontal: false, vertical: true)
            if !entries.isEmpty {
                sessionList(entries)
                if targets.isEmpty {
                    Text(String(localized: "Kein anderes Konto dieses Anbieters verfügbar.", bundle: .main))
                        .font(.callout).foregroundStyle(CockpitSignal.actionText)
                } else {
                    Picker(String(localized: "Umstellen auf", bundle: .main), selection: targetBinding(targets)) {
                        ForEach(targets) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Text(String(
                        localized: """
                        Jede Session wechselt über den normalen Laufzeitwechsel; Modell und Kontext bleiben. Erst wenn \
                        alle umgestellt sind, wird das Konto entfernt.
                        """,
                        bundle: .main,
                    ))
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            let running = entries.contains { context?.running($0.session.id) == true }
            if running {
                Text(String(
                    localized: """
                    Laufende Sessions erst umstellen oder stoppen: An einem entfernten Konto lassen sie sich nach \
                    einem Neustart weder fortsetzen noch umstellen.
                    """,
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(CockpitSignal.info).fixedSize(horizontal: false, vertical: true)
            }
            if let result {
                resultView(result)
            }
            buttons(entries: entries, targets: targets, running: running)
        }
        .padding(24)
        .cockpitResizableSheet(minWidth: 440, idealWidth: 560, minHeight: 300, idealHeight: 420)
        .interactiveDismissDisabled(isWorking)
    }

    private func summary(_ entries: [CockpitOrphanedAccountSessions.Entry]) -> String {
        guard !entries.isEmpty else {
            return candidate.detail + " " + String(
                localized: "Keine Session ist an dieses Konto gebunden.",
                bundle: .main,
            )
        }
        let leads = entries.filter(\.isLead).count
        return candidate.detail + " " + String(
            localized: "An dieses Konto sind \(entries.count) Sessions gebunden, davon \(leads) Projekt-Leads.",
            bundle: .main,
        )
    }

    private func sessionList(_ entries: [CockpitOrphanedAccountSessions.Entry]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(entries, id: \.session.id) { entry in
                    HStack {
                        Text(CockpitOrphanedAccountSessions.label(entry.session)).lineLimit(1)
                        Spacer()
                        if entry.isLead {
                            CockpitSignalBadge(String(localized: "Projekt-Lead", bundle: .main), role: .info)
                        }
                    }
                    .font(.callout)
                }
            }
            .padding(10)
        }
        .frame(minHeight: 100, maxHeight: .infinity)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
        .accessibilityLabel(String(localized: "Gebundene Sessions", bundle: .main))
    }

    private func resultView(_ result: AccountRemovalMoveResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(
                localized: "\(result.switched) von \(result.total) umgestellt; das Konto bleibt bestehen.",
                bundle: .main,
            ))
            .font(.callout.weight(.semibold)).foregroundStyle(CockpitSignal.workingText)
            ForEach(result.lines, id: \.self) { Text($0).font(.caption).foregroundStyle(CockpitSignal.secondary) }
        }
    }

    private func buttons(
        entries: [CockpitOrphanedAccountSessions.Entry],
        targets: [AccountRemovalTarget],
        running: Bool,
    ) -> some View {
        HStack {
            // Destructive stays apart on the left (artboard `Regeln`, sheet footer).
            Button(role: .destructive) { removeOnly() } label: {
                Text(entries.isEmpty ? candidate.removeTitle : String(localized: "Nur entfernen", bundle: .main))
                    .foregroundStyle(running || isWorking ? CockpitSignal.disabledText : CockpitSignal.actionText)
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .disabled(running)
            if isWorking {
                AccountBusyIndicator()
            }
            Spacer()
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            if !entries.isEmpty, !targets.isEmpty {
                Button(String(localized: "Umstellen und entfernen", bundle: .main)) {
                    moveAndRemove(entries, targets: targets)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
            }
        }
        .disabled(isWorking)
    }

    private func targetBinding(_ targets: [AccountRemovalTarget]) -> Binding<AccountID?> {
        Binding(get: { target ?? targets.first?.id }, set: { target = $0 })
    }

    private func removeOnly() {
        isWorking = true
        Task {
            await candidate.remove()
            dismiss()
        }
    }

    private func moveAndRemove(_ entries: [CockpitOrphanedAccountSessions.Entry], targets: [AccountRemovalTarget]) {
        guard let context, let chosen = target ?? targets.first?.id else { return }
        isWorking = true
        result = nil
        Task {
            let moved = await context.move(entries.map(\.session.id), candidate.provider, chosen)
            guard moved.switched == moved.total else {
                result = moved
                isWorking = false
                return
            }
            await candidate.remove()
            dismiss()
        }
    }
}

extension CockpitRootView {
    /// The workspace side of the removal sheet; switches run as a user-initiated batch.
    var accountRemovalContext: AccountRemovalContext {
        AccountRemovalContext(
            bound: { id in
                CockpitOrphanedAccountSessions.group(
                    allWorkspaceSessions, isKnown: { $0 != id }, isLead: isProjectLeadTile,
                )[id] ?? []
            },
            targets: { provider, excluded in accountRemovalTargets(provider, excluding: excluded) },
            move: { ids, provider, account in
                let receipts = await switchSessions(
                    ids, changes: .init(provider: provider, accountID: account), userInitiated: true,
                ) { _ in }
                return AccountRemovalMoveResult(
                    switched: receipts.filter { $0.outcome == .applied }.count, total: ids.count,
                    lines: receipts.filter { $0.outcome != .applied }.map(bulkReceiptText),
                )
            },
            running: { runtimeStore.runtime(for: $0)?.lifecycle.isRunning == true },
        )
    }

    func accountRemovalTargets(_ provider: RuntimeProviderID, excluding id: AccountID) -> [AccountRemovalTarget] {
        switch provider {
        case .claude:
            // An API target would ask for billing once per session; a signed-out one cannot start.
            let claude = ClaudeAccountsController.shared
            return claude.accounts.filter { $0.id != id && !$0.isAPI && claude.isReady($0.id) != false }
                .map { .init(id: $0.id, name: $0.alias) }
        case .openCode:
            return []
        default:
            let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
            // xAI profiles also read as Codex; only the source's own usage provider can take its model.
            // An older or connected local profile stores no usage provider; it is OpenAI.
            let usage = accountController.accounts.first { $0.id == id }?.usageProvider ?? .codex
            return accountController.accounts.filter {
                $0.id != id && $0.status.permitsSessionCreation && ($0.usageProvider ?? .codex) == usage
                    && RuntimeProviderCatalog.provider(of: $0.id, deepSeekAccountIDs: deepSeek) == provider
            }.map { .init(id: $0.id, name: $0.alias) }
        }
    }
}

extension ClaudeAccountsSection {
    func removalCandidate(_ account: ClaudeAccount) -> AccountRemovalCandidate {
        let controller = controller
        return AccountRemovalCandidate(
            id: account.id, alias: account.alias, provider: .claude,
            detail: account.isAPI
                ? String(localized: "Konto und Schlüssel werden entfernt.", bundle: .main)
                : String(localized: "Nur der Listeneintrag wird entfernt; der Ordner bleibt.", bundle: .main),
            removeTitle: String(localized: "Konto entfernen", bundle: .main),
            remove: {
                if account.isAPI {
                    _ = await controller.removeAPIKey(account.id, removeAccount: true)
                } else {
                    ClaudeRetiredAccounts.noteRemoved(account.id)
                    controller.remove(account.id)
                }
            },
        )
    }
}
