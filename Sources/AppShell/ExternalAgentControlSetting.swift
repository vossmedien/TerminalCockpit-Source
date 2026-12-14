import AppKit
import CockpitInboxFeature
import CryptoKit
import MacIntegration
import Security
import SessionInsightFeature
import SwiftUI

/// "Externe Agenten dürfen Sessions steuern" (default off). The app publishes it with the session
/// insight snapshot; the MCP helper and its CLI admit an external caller's runtime switch, goal,
/// stop, reopen or schedule control (`cockpit_schedule_*`) only while it is on
/// (`SessionControlAuthority`), and the app checks it again right before the effect (`CockpitControlGate`).
enum ExternalAgentControlSetting {
    static let key = "cockpit.external-agents.may-control-sessions"

    static var isOn: Bool {
        UserDefaults.cockpit.bool(forKey: key)
    }

    /// Publishes the toggle and, while it is on, only the token hash into the session snapshot. Waits
    /// for the keychain at most its deadline; without an answer no hash is published and external
    /// control stays refused until the next snapshot.
    static func apply(to snapshot: inout SessionInsightSnapshot) async {
        snapshot.externalAgentsMayControlSessions = isOn
        snapshot.externalControlTokenHash = isOn ? await ExternalControlToken.loadedHash() : nil
    }
}

/// The user-issued token that lets an external agent steer sessions. Only its SHA-256 travels in
/// the snapshot; a process without the token cannot claim the external identity even though the
/// identifier itself is self-declared.
enum ExternalControlToken {
    static let service = "de.exampleorg.TerminalCockpit.external-control"
    static let account = "token"
    static let environmentName = "COCKPIT_CONTROL_TOKEN"
    /// The hash lives in the data protection keychain too (TC#87), beside the token.
    static let hashItem = CockpitSecretStore.Item.externalControlTokenHash

    /// The hash as far as already loaded; nil refuses external control, it never waits.
    static var hash: String? {
        CockpitSecretStore.cockpit.string(hashItem)
    }

    static func loadedHash() async -> String? {
        guard case let .value(data) = await CockpitSecretStore.cockpit.value(hashItem) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The keychain's token; only the isolated lab reads its throwaway file instead (TC#429).
    static func current() -> String? {
        guard let labFile = CockpitBoardAcceptance.labControlTokenFile else { return read(baseQuery) }
        return CockpitLabTokenFile.token(at: labFile)
    }

    /// Returns the existing token or creates one when the stored hash no longer matches. The
    /// token lives in the data protection keychain, which never asks for the user's password.
    /// Without an answer from the keychain about the hash nothing is replaced: the token then
    /// stays unshown until the next try. On the main actor like `rotate` and `clear`, and it reads the
    /// hash again after the wait, so a rotation or a switch-off meanwhile is not undone.
    @MainActor
    @discardableResult
    static func ensure() async -> String? {
        guard await CockpitSecretStore.cockpit.value(hashItem) != .unavailable,
              ExternalAgentControlSetting.isOn else { return nil }
        let stored = CockpitSecretStore.cockpit.current(hashItem)
        if let token = current(), stored == .value(Data(sha256(token).utf8)) {
            return token
        }
        // One migration from the earlier file keychain: its ACL asks once for this app version,
        // then the token lives in the data protection keychain and no boot asks again.
        if let legacy = read(legacyQuery), save(legacy) {
            CockpitSecretStore.cockpit.set(hashItem, Data(sha256(legacy).utf8))
            return legacy
        }
        return rotate()
    }

    /// At boot: a token only when the keychain answered that no hash exists.
    @MainActor
    static func ensureWhenMissing() async {
        if await CockpitSecretStore.cockpit.value(hashItem) == .absent {
            await ensure()
        }
    }

    @discardableResult
    static func rotate() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        guard save(token) else { return nil }
        CockpitSecretStore.cockpit.set(hashItem, Data(sha256(token).utf8))
        return token
    }

    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
        SecItemDelete(legacyQuery as CFDictionary)
        CockpitSecretStore.cockpit.set(hashItem, nil)
    }

    private static func read(_ query: [String: Any]) -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func sha256(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    /// The earlier item in the file keychain; read once, never written again.
    private static var legacyQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func save(_ token: String) -> Bool {
        let update = SecItemUpdate(
            baseQuery as CFDictionary, [kSecValueData as String: Data(token.utf8)] as CFDictionary,
        )
        if update == errSecSuccess {
            return true
        }
        var attributes = baseQuery
        attributes[kSecValueData as String] = Data(token.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }
}

struct ExternalAgentControlToggle: View {
    @AppStorage(ExternalAgentControlSetting.key) private var isOn = false
    @State private var token: String?

    var body: some View {
        Group {
            Toggle(String(localized: "Externe Agenten dürfen Sessions steuern", bundle: .main), isOn: $isOn)
            Text(String(
                localized: """
                Agenten außerhalb des Cockpits (mit external_agent_id) dürfen dann per MCP Anbieter, Modell und Ziel \
                wechseln, Sessions stoppen und wieder öffnen, Projekte mit Lead anlegen sowie Zeitpläne anlegen und \
                verwalten. Cockpit-Sessions behalten ihre engeren Rechte. Die Kennung ist selbst erklärt: Jeder \
                Prozess unter deinem macOS-Benutzer kann sie annehmen. Das ist eine Richtlinien-, keine Sandbox-Grenze.
                """,
                bundle: .main,
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Text(String(
                localized: """
                CLI- und Skriptsteuerung (TerminalCockpitMemoryServer) wirkt nur, solange das Cockpit läuft, \
                dieser Schalter an ist und COCKPIT_CONTROL_TOKEN das Token unten enthält; sonst lehnt sie mit \
                Code ab und speichert nichts.
                """,
                bundle: .main,
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if isOn {
                Text(String(
                    localized: """
                    Für Steuerbefehle braucht der externe Agent zusätzlich dieses Token. Setze es in seiner \
                    Umgebung als COCKPIT_CONTROL_TOKEN oder übergib es als control_token. Ohne Token wird \
                    nichts ausgeführt.
                    """,
                    bundle: .main,
                ))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if let token {
                    HStack(spacing: 8) {
                        Text(token)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(2)
                        Button(String(localized: "Kopieren", bundle: .main)) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(token, forType: .string)
                        }
                        Button(String(localized: "Token erneuern", bundle: .main)) {
                            self.token = ExternalControlToken.rotate()
                        }
                    }
                } else {
                    Text(String(localized: "Token konnte nicht im Schlüsselbund gespeichert werden.", bundle: .main))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: isOn) { _, enabled in
            if enabled {
                Task { token = await ExternalControlToken.ensure() }
            } else {
                ExternalControlToken.clear()
                token = nil
            }
        }
        .task {
            token = isOn ? await ExternalControlToken.ensure() : nil
        }
    }
}
