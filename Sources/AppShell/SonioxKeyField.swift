import CockpitInboxFeature
import DesignSystem
import SwiftUI
import VoiceInputFeature

/// The Soniox API key for fast cloud dictation; kept in the keychain, never shown again.
struct SonioxKeyField: View {
    let credentials: any VoiceCloudCredentialStoring
    @State private var draft = ""
    @State private var hasKey = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Text(String(localized: "Soniox-API-Schlüssel (schnelle Cloud-Erkennung)", bundle: .main))
            if hasKey {
                HStack {
                    Label(
                        String(localized: "Hinterlegt – Diktat läuft über Soniox", bundle: .main),
                        systemImage: "checkmark.seal",
                    )
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "Entfernen", bundle: .main), role: .destructive) {
                        credentials.remove()
                        hasKey = credentials.hasKey
                    }
                }
            } else {
                HStack {
                    SecureField(String(localized: "snx_…", bundle: .main), text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(String(localized: "Soniox-API-Schlüssel", bundle: .main))
                    Button(String(localized: "Speichern", bundle: .main), action: save)
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if failed {
                Text(String(
                    localized: "Der Schlüssel konnte nicht im Schlüsselbund gespeichert werden.",
                    bundle: .main,
                ))
                .font(.callout).foregroundStyle(.red)
            }
        }
        .onAppear { hasKey = credentials.hasKey }
    }

    private func save() {
        do {
            try credentials.save(draft)
            draft = ""
            failed = false
        } catch {
            failed = true
        }
        hasKey = credentials.hasKey
    }
}

extension VoiceInputController {
    /// The stored API key of the cloud speech service, if dictation can use one.
    var cloudCredentials: (any VoiceCloudCredentialStoring)? {
        service?.cloudCredentials
    }
}
