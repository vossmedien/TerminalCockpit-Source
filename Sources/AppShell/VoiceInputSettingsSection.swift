import DesignSystem
import SwiftUI

struct VoiceInputSettingsSection: View {
    static let liveTypingKey = "cockpit.voice.live-typing"
    @AppStorage(Self.liveTypingKey) private var typesLive = true
    @Binding var preferredLocaleIdentifier: String
    @Binding var usesPreciseLocalTranscription: Bool
    @Binding var customTerms: String
    @Bindable var controller: VoiceInputController

    var body: some View {
        Section("Spracheingabe") {
            Picker("Erkennungssprache", selection: localeBinding) {
                ForEach(controller.supportedLocales) { locale in
                    Text(locale.title).tag(locale.id)
                }
            }
            .disabled(controller.supportedLocales.isEmpty)
            Toggle(
                String(localized: "Präzise lokale Erkennung (Whisper)", bundle: .main),
                isOn: $usesPreciseLocalTranscription,
            )
            .accessibilityHint(precisionHint)
            Toggle(
                String(localized: "Wörter live in die Session tippen", bundle: .main),
                isOn: $typesLive,
            )
            .help(String(
                localized: "Der Text erscheint beim Sprechen sofort in der Eingabe und wird live korrigiert.",
                bundle: .main,
            ))
            VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                Text(String(localized: "Eigene Schreibweisen", bundle: .main))
                TextField(
                    String(localized: "z. B. TerminalCockpit, Example Studio, SwiftUI", bundle: .main),
                    text: $customTerms,
                    axis: .vertical,
                )
                .lineLimit(2 ... 5)
                .accessibilityLabel(String(
                    localized: "Eigene Schreibweisen für das Diktat",
                    bundle: .main,
                ))
            }
            supportingText(privacyExplanation)
            supportingText(vocabularyExplanation)
        }
    }

    private var localeBinding: Binding<String> {
        Binding(
            get: { controller.selectedLocaleIdentifier ?? "" },
            set: {
                preferredLocaleIdentifier = $0
                controller.selectLocale($0)
            },
        )
    }

    private var precisionHint: String {
        String(
            localized:
            "Für Terminaldiktate ohne Live-Text. Sichtbarer Live-Text wird beim Senden direkt übernommen.",
            bundle: .main,
        )
    }

    private var privacyExplanation: String {
        if controller.cloudCredentials?.hasKey == true {
            return String(
                localized: "Mit Soniox-Schlüssel wird das Audio beim Diktieren an Soniox gestreamt und dort erkannt; ",
                bundle: .main,
            ) + String(localized: "ohne Schlüssel oder Verbindung erkennt das Cockpit lokal.", bundle: .main)
        }
        return
            String(
                localized: "Audio bleibt im Arbeitsspeicher und wird nie hochgeladen. Apple Speech liefert ",
                bundle: .main,
            )
            + String(
                localized: "Live-Text wird gesendet. Ohne Live-Text erzeugt Whisper lokal das Ergebnis. ",
                bundle: .main,
            )
            + String(
                localized: "Beim ersten Einsatz wird nur das Modell geladen. Danach funktioniert es offline.",
                bundle: .main,
            )
    }

    private var vocabularyExplanation: String {
        String(
            localized: "Eigene Schreibweisen werden durch Kommas, Semikolons oder neue Zeilen getrennt. ",
            bundle: .main,
        )
            + String(
                localized: "Projektname, Dateinamen und Code-Bezeichner ergänzt das Cockpit automatisch.",
                bundle: .main,
            )
    }

    private func supportingText(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
