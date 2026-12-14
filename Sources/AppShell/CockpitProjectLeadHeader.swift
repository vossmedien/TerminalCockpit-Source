import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

/// Existing project parents and receipt facts; selecting a lead starts no runtime or model call.
struct CockpitProjectLeadHeader: View {
    let project: String
    let lead: WorkspaceSession?
    let status: String
    let candidates: [WorkspaceSession]
    let contacts: [NativeInstructionRecord]
    let leadBinding: ProjectLeadBinding?
    let historySourceKey: String?
    let unreadMessages: CockpitProjectLeadUnreadMessages
    let choose: (WorkspaceSession) async throws -> Void
    let chat: () -> Void
    let openSession: (() -> Void)?
    let repairConnection: ((UUID) async throws -> String)?
    @State private var isChoosing = false
    @State private var notice: String?
    @State private var repairID = UUID()

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { stripIdentity; Spacer(minLength: 8); controls }
            VStack(alignment: .leading, spacing: 8) { stripIdentity; controls }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .cockpitSignalSurface(radius: CockpitRadius.tile)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Projekt-Lead für \(project)")
        .accessibilityValue("\(leadSummary). \(status)")
    }

    static func contactStatus(_ receipt: NativeInstructionReceipt) -> String {
        if case let .deliveryUnclear(_, detail) = CockpitRootView.automaticProjectLeadLaunchOutcome(receipt) {
            return detail
        }
        return CockpitRootView.companionChatMessageStatus(receipt)
    }

    private var stripIdentity: some View {
        HStack(spacing: 10) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.callout.weight(.semibold)).foregroundStyle(CockpitSignal.info)
                .frame(width: 28, height: 28)
                .background(CockpitSignal.surfaceRaised, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Projekt-Lead").font(.cockpitSignal(.subheadline)).foregroundStyle(CockpitSignal.paper)
                Text(leadSummary).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
                Text(notice ?? status).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button("Mit Lead chatten", systemImage: "bubble.left.and.bubble.right") {
                if let leadBinding {
                    unreadMessages.markRead(for: leadBinding)
                }
                chat()
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .disabled(isChoosing)
            .overlay(alignment: .topTrailing) {
                // Unread lead answers wait for you: the one coral mark of this strip.
                if unreadCount > 0 {
                    CockpitSignalCount(unreadCount, isYourTurn: true)
                        .offset(x: 8, y: -8)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityHint(unreadCount == 0
                ? "Öffnet den Projektchat und aktiviert den Lead bei Bedarf"
                : "Öffnet den Projektchat und markiert neue Lead-Antworten als gelesen")
            .help(coverageDescription)
            .accessibilityValue(coverageDescription)
            if let openSession {
                Button("Terminal öffnen", systemImage: "terminal") { openSession() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .disabled(isChoosing)
            }
            Menu {
                if let notice {
                    Text(notice)
                }
                Section("Projekt") {
                    Text(project)
                    Text(status)
                    if let lead {
                        Text("\(lead.session) · \(lead.model) · \(lead.reasoning) · \(lead.account)")
                    }
                }
                Section("Letzte Kontakte") {
                    if contacts.isEmpty {
                        Text("Noch keine dauerhaft aufgenommene Nachricht.")
                    } else {
                        ForEach(contacts, id: \.receipt.receiptID) { contact in
                            Text(contactSummary(contact))
                        }
                    }
                }
                if !candidates.isEmpty {
                    Menu("Bestehende Session zuordnen") {
                        ForEach(candidates) { session in
                            Button("\(session.session) · \(session.account)") {
                                isChoosing = true; notice = nil
                                Task {
                                    defer { isChoosing = false }
                                    do { try await choose(session) }
                                    catch { notice = "Lead-Zuordnung konnte nicht dauerhaft gespeichert werden." }
                                }
                            }
                        }
                    }
                }
                if let repairConnection {
                    Button("Verwaiste Verbindung reparieren") {
                        isChoosing = true; notice = nil
                        Task {
                            defer { isChoosing = false }
                            do { notice = try await repairConnection(repairID) }
                            catch { notice = error.localizedDescription }
                        }
                    }
                    .disabled(isChoosing)
                }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(CockpitSignal.paper)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: CockpitLayout.minimumInteractiveSize, height: CockpitLayout.minimumInteractiveSize)
            .background(CockpitSignal.surfaceRaised, in: Circle())
            .contentShape(Circle())
            .help(String(localized: "Details zum Projekt-Lead", bundle: .main))
            .accessibilityLabel("Details zum Projekt-Lead")
        }
    }

    private var leadSummary: String {
        guard let lead else { return "Projektkoordination bereit" }
        return "Koordination über \(lead.session)"
    }

    private var coverage: CockpitProjectLeadUnreadMessages.DetailCoverage {
        guard let leadBinding, let historySourceKey else { return .unknown }
        return unreadMessages.detailCoverage(for: leadBinding, sourceKey: historySourceKey)
    }

    private var unreadCount: Int {
        switch coverage {
        case .unknown: 0
        case let .partial(count): count ?? 0
        case let .lastKnown(count): count
        }
    }

    private var coverageDescription: String {
        switch coverage {
        case .unknown: "Ungelesene Lead-Antworten noch nicht geprüft. Zum Laden den Projektchat öffnen."
        case .partial(nil): "Projektchat teilweise geladen. Ungelesene Antworten noch nicht vollständig geprüft."
        case let .partial(count?): "Im geladenen Teilverlauf zuletzt \(count) ungelesene Lead-Antworten."
        case let .lastKnown(count): "Letzter geladener Stand: \(count) ungelesene Lead-Antworten."
        }
    }

    private func contactSummary(_ contact: NativeInstructionRecord) -> String {
        let sender = contact.receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope
            ? "iPhone → Lead" : "Du → Lead"
        return "\(sender) · \(Self.contactStatus(contact.receipt))"
    }
}
