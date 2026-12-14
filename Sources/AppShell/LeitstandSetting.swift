import AppKit
import LeitstandRelayAdapter
import MacIntegration
import SwiftUI

/// The web dashboard's connection (ADR 0064): off until the user enters the relay and its key.
enum LeitstandSetting {
    static let enabledKey = "cockpit.leitstand.enabled"
    static let relayKey = "cockpit.leitstand.relay-url"
    static let mayActKey = "cockpit.leitstand.may-act"
    static let tokenItem = CockpitSecretStore.Item.leitstandRelayToken

    static var isEnabled: Bool {
        CockpitBoardAcceptance.active != nil || UserDefaults.cockpit.bool(forKey: enabledKey)
    }

    /// "Leitstand darf handeln": on unless switched off; off makes the dashboard read-only.
    static var mayAct: Bool {
        guard CockpitBoardAcceptance.active == nil else { return false }
        return UserDefaults.cockpit.object(forKey: mayActKey) as? Bool ?? true
    }

    static var relayURL: URL? {
        CockpitBoardAcceptance.active?.relayURL ?? relayURL(UserDefaults.cockpit.string(forKey: relayKey) ?? "")
    }

    /// Only an encrypted WebSocket address; plain `ws` passes for this Mac itself (a local test relay).
    static func relayURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), let host = url.host(),
              url.scheme == "wss" || (url.scheme == "ws" && ["127.0.0.1", "localhost"].contains(host))
        else { return nil }
        return url
    }

    /// The page the relay serves: the same host over HTTP(S).
    static var dashboardURL: URL? {
        guard let relay = relayURL,
              var parts = URLComponents(url: relay, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = relay.scheme == "wss" ? "https" : "http"
        parts.path = "/"
        return parts.url
    }

    /// What the heartbeat tells the iPhone: the dashboard's address while the connection is switched on.
    static var companionDashboardURL: String? {
        isEnabled ? dashboardURL?.absoluteString : nil
    }

    static func token() async -> String? {
        if CockpitBoardAcceptance.active != nil {
            return CockpitBoardAcceptance.FixtureCredentials.value
        }
        guard case let .value(data) = await CockpitSecretStore.cockpit.value(tokenItem) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// What a disabled "Dashboard öffnen" says where no relay address is stored.
    static var missingDashboardHint: String {
        String(
            localized: "Trage zuerst in den Einstellungen unter „Leitstand im Browser“ die Adresse des Relays ein.",
            bundle: .main,
        )
    }

    @MainActor
    static func openDashboard() {
        if let url = dashboardURL {
            NSWorkspace.shared.open(url)
        }
    }
}

struct LeitstandSettingsSection: View {
    @AppStorage(LeitstandSetting.enabledKey) private var isEnabled = false
    @AppStorage(LeitstandSetting.relayKey) private var relay = ""
    @AppStorage(LeitstandSetting.mayActKey) private var mayAct = true
    @State private var token = ""
    /// The address while it is typed. Only a submitted one is stored: every stored address is dialled
    /// with the key, and a half-typed one names someone else's host.
    @State private var address = ""
    private let leitstand = CockpitLeitstand.shared

    var body: some View {
        Section(String(localized: "Leitstand im Browser", bundle: .main)) {
            Toggle(String(localized: "Mit dem Leitstand verbinden", bundle: .main), isOn: $isEnabled)
            HStack {
                TextField(
                    String(localized: "Adresse des Relays", bundle: .main), text: $address,
                    prompt: Text(verbatim: "wss://…/mac"),
                )
                .onSubmit(saveAddress)
                Button(String(localized: "Übernehmen", bundle: .main), action: saveAddress)
                    .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines) == relay)
            }
            HStack {
                SecureField(
                    String(localized: "Zugangsschlüssel", bundle: .main), text: $token,
                    prompt: Text(String(localized: "Neuen Schlüssel eintragen", bundle: .main)),
                )
                Button(String(localized: "Speichern", bundle: .main), action: saveToken)
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Toggle(String(localized: "Leitstand darf handeln", bundle: .main), isOn: $mayAct)
            LabeledContent(String(localized: "Verbindung", bundle: .main), value: status)
            Button(String(localized: "Dashboard öffnen", bundle: .main), action: LeitstandSetting.openDashboard)
                .disabled(LeitstandSetting.relayURL(relay) == nil)
            Text(String(
                localized: """
                Die App wählt sich zum Relay hinaus und liefert nur, was gerade jemand im Browser ansieht. Mit \
                „Leitstand darf handeln“ nimmt sie von dort Antworten, Freigaben, „Passt / Noch kaputt“ und \
                neue Tickets an; ausgeschaltet ist der Leitstand nur zum Lesen.
                """,
                bundle: .main,
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .onAppear { address = relay }
        .onChange(of: isEnabled) { apply() }
    }

    private var status: String {
        guard isEnabled else { return String(localized: "aus", bundle: .main) }
        guard LeitstandSetting.relayURL(relay) != nil else {
            return String(localized: "Adresse fehlt oder ist nicht verschlüsselt (wss://)", bundle: .main)
        }
        return switch leitstand.state {
        case .open: String(localized: "verbunden", bundle: .main)
        case .connecting, .stopped: String(localized: "verbindet …", bundle: .main)
        case .missingToken: String(localized: "Zugangsschlüssel fehlt", bundle: .main)
        case .rejected: String(localized: "Das Relay lehnt den Zugangsschlüssel ab", bundle: .main)
        case .waiting: String(localized: "nicht erreichbar, neuer Versuch läuft", bundle: .main)
        }
    }

    private func apply() {
        Task { await leitstand.reconcile() }
    }

    private func saveAddress() {
        relay = address.trimmingCharacters(in: .whitespacesAndNewlines)
        address = relay
        apply()
    }

    private func saveToken() {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        CockpitSecretStore.cockpit.set(LeitstandSetting.tokenItem, Data(value.utf8))
        token = ""
        Task { await leitstand.reconnect() }
    }
}
