import CompanionAPI
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import VoiceConversationAdapter
import VoiceConversationFeature

struct SettingsView: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var hasOpenAIKey = false
    @State private var confirmsReset = false

    var body: some View {
        Form {
            CompanionPairingSection()
            Section("Mac") {
                ConnectionLine()
                if let beat = sync.heartbeat {
                    LabeledContent("Mac", value: beat.macName)
                    LabeledContent("Cockpit-Build", value: beat.appBuild)
                    LabeledContent("Freigabe", value: beat.accessLevel.label)
                }
                LabeledContent("Zustellung") {
                    Text(environment.lane.isDirect ? "Direkt über das Tailnet" : "Über iCloud")
                }
                .accessibilityIdentifier("settings.lane")
                DashboardLink(title: "Dashboard öffnen")
                if let error = sync.lastError {
                    Text(error).font(.footnote).foregroundStyle(Theme.paper)
                }
                Text("""
                Mit Tailscale kommen Nachrichten direkt an, ohne Tailscale läuft alles über iCloud weiter. \
                Was das iPhone darf, legst du auf dem Mac unter Einstellungen → iPhone-Companion fest.
                """)
                .font(.footnote).foregroundStyle(.secondary)
            }
            PushPermissionSection()
            Section {
                VoiceCredentialSettings(
                    isConfigured: $hasOpenAIKey,
                    available: { try await OpenAILiveCredential.isConfigured() },
                    save: { try await OpenAILiveCredential.save($0) },
                    remove: { try await OpenAILiveCredential.remove() },
                )
            } header: {
                Text("Sprachunterhaltung")
            } footer: {
                Text("""
                Im sichtbaren Gespräch werden Audio und Gesprächskontext an OpenAI übertragen. Die Stimme ist \
                KI-generiert; es entstehen API-Kosten. Der Schlüssel bleibt auf diesem iPhone. \
                Diktieren außerhalb des Gesprächs verwendet weiterhin die lokale Erkennung.
                """)
            }
            Section("Empfangene Mitteilungen") {
                let entries = PushLog.entries.reversed()
                if entries.isEmpty {
                    Text("Noch keine.").foregroundStyle(.secondary)
                }
                ForEach(Array(entries.prefix(12))) { entry in
                    HStack {
                        Image(systemName: entry.kind == .push ? "bell.badge" : "arrowshape.turn.up.left")
                            .foregroundStyle(entry.kind == .push ? Theme.actionText : Theme.doneText)
                        Text(entry.project ?? "–")
                        Spacer()
                        if let askedAt = entry.askedAt {
                            Text(String(format: "%.1f s", entry.at.timeIntervalSince(askedAt)))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                        Text(entry.at, format: .dateTime.hour().minute().second())
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
            }
            MeasurementSection()
            Section {
                Button("Gespiegelte Daten auf diesem iPhone löschen", role: .destructive) { confirmsReset = true }
            } footer: {
                Text("Entfernt nur den lokalen Zwischenspeicher. Trennen geht auf dem Mac.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(AppBackground())
        .navigationTitle("Einstellungen")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Fertig") { dismiss() } } }
        .confirmationDialog("Lokale Daten löschen?", isPresented: $confirmsReset) {
            Button("Löschen", role: .destructive) { sync.reset() }
        }
    }
}

/// The delivery measurement (TC#59): what it holds, its 95th percentiles and the CSV export. Times only.
private struct MeasurementSection: View {
    @State private var deliveries = PushLog.deliveries()
    @State private var coldStarts = PushLog.coldStarts()

    var body: some View {
        Section {
            LabeledContent("Befehle", value: "\(deliveries.count)")
            LabeledContent("Mac gelesen (P95)", value: Self.p95(deliveries.compactMap { entry in
                entry.macReadAt.map { $0.timeIntervalSince(entry.createdAt) }
            }))
            LabeledContent("An Session übergeben (P95)", value: Self.p95(deliveries.compactMap { entry in
                entry.sessionDeliveredAt.map { $0.timeIntervalSince(entry.createdAt) }
            }))
            LabeledContent("Kaltstart aus Cache (P95)", value: Self.p95(coldStarts.map(\.cacheSeconds)))
            ShareLink(
                item: MeasurementExport(csv: PushLog.measurementCSV(deliveries: deliveries, coldStarts: coldStarts)),
                preview: SharePreview("Zustellmessung"),
            ) {
                Label("Messprotokoll exportieren (CSV)", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("settings.measurement.export")
            Button("Messprotokoll leeren", role: .destructive) {
                PushLog.clearMeasurements()
                deliveries = []
                coldStarts = []
            }
        } header: {
            Text("Zustellmessung")
        } footer: {
            Text("""
            Je Befehl: gesendet (iPhone-Uhr), vom Mac gelesen und an die Session übergeben (Mac-Uhr), Quittung \
            sichtbar. Nur Zeiten und Befehlsarten, kein Text; bleibt auf diesem iPhone.
            """)
        }
        .onAppear {
            deliveries = PushLog.deliveries()
            coldStarts = PushLog.coldStarts()
        }
    }

    static func p95(_ values: [Double]) -> String {
        guard !values.isEmpty else { return "–" }
        let sorted = values.sorted()
        let index = Int((Double(sorted.count) * 0.95).rounded(.up)) - 1
        return sorted[min(sorted.count - 1, max(0, index))].formatted(.number.precision(.fractionLength(1))) + " s"
    }
}

/// The CSV as a file for the share sheet.
private struct MeasurementExport: Transferable {
    let csv: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .commaSeparatedText) { Data($0.csv.utf8) }
            .suggestedFileName("cockpit-zustellmessung.csv")
    }
}

extension CompanionAccessLevel {
    var label: String {
        switch self {
        case .off: String(localized: "Aus")
        case .readOnly: String(localized: "Nur lesen")
        case .answer: String(localized: "Antworten")
        case .steer: String(localized: "Steuern")
        }
    }
}
