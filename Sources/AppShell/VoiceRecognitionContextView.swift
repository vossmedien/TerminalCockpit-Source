import DesignSystem
import Foundation
import SwiftUI
import VoiceInputFeature

struct VoiceRecognitionContextView: View {
    @Bindable var controller: VoiceInputController
    let localeChanged: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Picker("Erkennungssprache", selection: localeBinding) {
                ForEach(controller.supportedLocales) { locale in
                    Text(locale.title).tag(locale.id)
                }
            }
            .disabled(controller.supportedLocales.isEmpty)
            .accessibilityHint(String(
                localized: "Legt die lokale Erkennungssprache für die nächste Aufnahme fest",
                bundle: .main,
            ))
            LabeledContent(String(localized: "Angefordert", bundle: .main)) {
                Text(localeTitle(controller.requestedLocaleIdentifier ?? controller.selectedLocaleIdentifier))
            }
            LabeledContent(String(localized: "Tatsächlich verwendet", bundle: .main)) {
                Text(localeTitle(controller.effectiveLocaleIdentifier))
            }
            LabeledContent("Audioeingang") {
                Text(controller.inputDeviceName ?? "Wird beim Aufnahmestart ermittelt")
                    .lineLimit(1)
            }
            microphoneActivity
            if controller.isCapturing,
               controller.selectedLocaleIdentifier != controller.requestedLocaleIdentifier {
                Text(String(localized: "Die geänderte Sprache gilt für die nächste Aufnahme.", bundle: .main))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var microphoneActivity: some View {
        LabeledContent(String(localized: "Mikrofonaktivität", bundle: .main)) {
            HStack(spacing: CockpitSpacing.small) {
                ProgressView(value: controller.inputLevel)
                    .frame(width: 100)
                Text(microphoneActivityTitle)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel("Mikrofonstatus")
        .accessibilityValue(
            "\(microphoneActivityTitle), \(Int((controller.inputLevel * 100).rounded())) Prozent",
        )
    }

    private var localeBinding: Binding<String> {
        Binding(
            get: { controller.selectedLocaleIdentifier ?? "" },
            set: {
                controller.selectLocale($0)
                localeChanged($0)
            },
        )
    }

    private var microphoneActivityTitle: String {
        guard controller.phase == .recording else { return "Nicht aktiv" }
        return controller.inputLevel > 0.02 ? String(localized: "Signal erkannt", bundle: .main) : "Kein Signal"
    }

    private func localeTitle(_ identifier: String?) -> String {
        guard let identifier else { return String(localized: "Wird geprüft", bundle: .main) }
        return controller.supportedLocales.first(where: { $0.id == identifier })?.title
            ?? VoiceRecognitionLocale(identifier: identifier).title
    }
}
