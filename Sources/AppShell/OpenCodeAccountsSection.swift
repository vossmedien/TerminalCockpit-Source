import CoreDomain
import DesignSystem
import Foundation
import Observation
import OpenCodeAdapter
import ReleaseChannelFeature
import SwiftUI

/// The OpenCode accounts in the account window: every account the user added, with its own sign-in,
/// models and identity, in the user's order. Adding happens through the same provider bar as
/// Claude and Codex accounts; there is no separate screen.
struct OpenCodeAccountsSection: View {
    private let controller = OpenCodeAccountsController.shared
    @State private var pendingRemoval: OpenCodeAccountIdentity?
    @State private var edited: OpenCodeAccountIdentity?
    @State private var editedAlias = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(OpenCodeSessionSupport.accountName, systemImage: "terminal")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                Spacer()
                Button(String(localized: "OpenCode-Konto …", bundle: .main)) {
                    edited = nil
                    editedAlias = ""
                    controller.notice = nil
                    showsAdd = true
                }
                .accessibilityIdentifier("accounts.opencode.section.add")
            }
            .padding(.top, 16).padding(.bottom, 6)
            if let notice = controller.notice {
                Text(notice).font(.caption).foregroundStyle(CockpitSignal.info)
                    .accessibilityIdentifier("accounts.opencode.notice")
            }
            if controller.accounts.isEmpty {
                Text(String(
                    localized: "Noch kein OpenCode-Konto. Unten „OpenCode“ wählen, Namen eingeben und anmelden.",
                    bundle: .main,
                ))
                .font(.callout).foregroundStyle(.secondary).padding(.vertical, 10)
            }
            ForEach(controller.accounts) { account in
                OpenCodeAccountRow(
                    account: account,
                    detail: controller.detail(for: account.id),
                    signingIn: controller.signingIn.contains(account.id),
                    rename: { beginRename(account) },
                    remove: { pendingRemoval = account },
                )
                .accountCard()
                .padding(.bottom, 8)
            }
        }
        .task { await controller.refresh() }
        .cockpitSheet(isPresented: $showsAdd) {
            OpenCodeAccountSheet(
                title: String(localized: "OpenCode-Konto anlegen", bundle: .main), alias: "",
                save: { await controller.add(alias: $0) },
            )
        }
        .cockpitSheet(item: $edited) { account in
            OpenCodeAccountSheet(
                title: String(localized: "OpenCode-Konto umbenennen", bundle: .main), alias: account.alias,
                save: { value in
                    controller.rename(account.id, to: value)
                },
            )
        }
        .confirmationDialog(
            String(localized: "OpenCode-Konto entfernen?", bundle: .main),
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: {
                    if !$0 {
                        pendingRemoval = nil
                    }
                },
            ),
            titleVisibility: .visible,
        ) {
            Button(String(localized: "Aus der Liste entfernen", bundle: .main), role: .destructive) {
                if let pendingRemoval {
                    _ = controller.remove(pendingRemoval.id)
                }
                pendingRemoval = nil
            }
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { pendingRemoval = nil }
        } message: {
            Text(String(
                localized: "Der Ordner des Kontos bleibt auf der Festplatte; seine Sessions bleiben erhalten.",
                bundle: .main,
            )
                + " " + String(localized: "Laufende Kacheln müssen vorher beendet sein.", bundle: .main))
        }
    }

    @State private var showsAdd = false

    private func beginRename(_ account: OpenCodeAccountIdentity) {
        edited = account
        editedAlias = account.alias
    }
}
