import CockpitInboxFeature
import ReleaseChannelFeature
import SwiftUI

struct APIAccountCredentialEditor: View {
    let entry: ProviderKeyEntry
    @State private var draft = ""
    @State private var configured: Bool?
    @State private var editing = false
    @State private var runningText = ""
    @State private var operation: Task<Void, Never>?

    private enum Action: Equatable { case presence, check, save, remove }

    private var key: String {
        "key:" + entry.id
    }

    private var busy: Bool {
        AccountFeedback.shared.running.contains(key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: entry.title).font(.subheadline)
            if entry.isExternallyManaged() {
                Label(String(localized: "Über Startumgebung bereitgestellt", bundle: .main), systemImage: "link")
                    .font(.caption).foregroundStyle(.secondary)
                Text(String(
                    localized: "Dieser Zugang stammt aus OPENAI_API_KEY und ist hier nicht änderbar.",
                    bundle: .main,
                )).font(.caption).foregroundStyle(.secondary)
            } else if configured == true, !editing {
                HStack {
                    Label(String(localized: "Schlüssel hinterlegt", bundle: .main), systemImage: "checkmark.seal")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "Ersetzen", bundle: .main)) { editing = true }
                    Button(String(localized: "Entfernen", bundle: .main), role: .destructive) { run(.remove) }
                }.font(.caption)
            } else if configured == false || editing {
                HStack {
                    SecureField(entry.placeholder, text: $draft).textFieldStyle(.roundedBorder)
                        .accessibilityLabel(entry.title)
                    Button(String(localized: "Speichern", bundle: .main)) { run(.save) }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if editing {
                        Button(String(localized: "Abbrechen", bundle: .main)) { draft = ""; editing = false }
                    }
                }
            }
            AccountCheckRow(
                key: key, label: entry.title, check: { run(.check) }, runningText: runningText,
                identifier: "api-account.check",
            )
        }
        .disabled(busy)
        .task { run(.presence) }
        .onDisappear { operation?.cancel(); draft = "" }
    }

    private func run(_ action: Action) {
        guard !busy else { return }
        let value = draft
        if action == .save {
            draft = ""
        }
        runningText = switch action {
        case .save: String(localized: "Speichern und beim Anbieter prüfen …", bundle: .main)
        case .remove: String(localized: "Entfernen …", bundle: .main)
        case .presence, .check: String(localized: "Prüfung läuft …", bundle: .main)
        }
        operation = Task {
            if action == .presence {
                do {
                    configured = try await entry.isConfigured()
                } catch {
                    AccountFeedback.shared.report(key, Self.keychainFailure(error))
                }
                return
            }
            await AccountFeedback.shared.run(key) { await perform(action, value: value) }
        }
    }

    /// Closing cancels the work; a late answer is then not adopted and a mutation never retried.
    private func perform(_ action: Action, value: String) async -> AccountFeedbackResult {
        let unconfirmed = String(
            localized: "Erneut „Status prüfen“; bei Wiederholung den Mac neu anmelden.",
            bundle: .main,
        )
        do {
            switch action {
            case .presence, .check: break
            case .save:
                guard !entry.isExternallyManaged(), try await entry.save(value) else {
                    return .failure(String(localized: "Speichern nicht bestätigt.", bundle: .main), next: unconfirmed)
                }
            case .remove:
                guard !entry.isExternallyManaged(), try await entry.remove() else {
                    return .failure(String(localized: "Entfernen nicht bestätigt.", bundle: .main), next: unconfirmed)
                }
            }
            configured = try await entry.isConfigured()
            if action != .check {
                editing = false
            }
        } catch {
            return Self.keychainFailure(error)
        }
        if action == .remove {
            return .success(String(localized: "Schlüssel entfernt", bundle: .main), check: false)
        }
        return await entry.verify()
    }

    private static func keychainFailure(_ error: Error) -> AccountFeedbackResult {
        .failure(
            String(
                localized: "Schlüsselbundzugriff nicht bestätigt (Fehler \((error as NSError).code)).",
                bundle: .main,
            ),
            next: String(localized: "Erneut „Status prüfen“; bei Wiederholung den Mac neu anmelden.", bundle: .main),
        )
    }
}

extension ProviderKeyEntry {
    /// "Status prüfen": the keychain first, then the provider itself wherever it can be asked.
    func verify() async -> AccountFeedbackResult {
        if !isExternallyManaged(), await (try? isConfigured()) != true {
            return .httpStatus(nil)
        }
        let replace = String(localized: "Schlüssel in der Anbieter-Konsole prüfen und „Ersetzen“.", bundle: .main)
        switch onlineCheck {
        case .unavailable:
            return .init(
                kind: .warning, text: String(localized: "Hinterlegt; online nicht prüfbar", bundle: .main),
            )
        case .usage:
            guard let usageAccountID, let controller = CockpitUsageBridge.shared.controller else {
                return .failure(
                    String(localized: "Nicht erreichbar: Nutzungsabfrage nicht bereit.", bundle: .main),
                    next: String(localized: "In einigen Sekunden erneut prüfen.", bundle: .main),
                )
            }
            return await .usage(controller.refreshAccount(usageAccountID), invalidNext: replace)
        case let .httpStatus(read):
            return await AccountFeedbackResult.bounded(read)
        }
    }
}
