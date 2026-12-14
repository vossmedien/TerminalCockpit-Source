import Diagnostics
import SwiftUI

/// Presents supplied observations. Rendering never probes a dependency or repairs its state.
struct DependencyDiagnosticView: View {
    let snapshot: DependencyDiagnosticSnapshot

    var body: some View {
        DisclosureGroup(String(localized: "Abhängigkeiten und Beobachtungen", bundle: .main)) {
            VStack(alignment: .leading, spacing: 8) {
                if snapshot.rows.isEmpty {
                    Text(String(localized: "Keine Beobachtungen für diese Auswahl vorhanden.", bundle: .main))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(snapshot.rows) { row in
                    observation(row)
                }
                if snapshot.isTruncated {
                    Text(String(localized: "Die Diagnoseauswahl ist begrenzt.", bundle: .main))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.top, 6)
        }
        .accessibilityIdentifier("dependency.observations")
    }

    private func observation(_ row: DependencyDiagnosticRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(kind(row.key.kind)).font(.caption.weight(.semibold))
                Spacer()
                Text(state(row.state)).font(.caption)
            }
            Text(reason(row)).font(.caption).foregroundStyle(.secondary)
            Text(row.key.scopeID).font(.caption2.monospaced()).foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let source = row.source {
                Text(origin(source)).font(.caption2).foregroundStyle(.secondary)
            }
            if let date = row.observedAt {
                Text(date, format: .dateTime.day().month().year().hour().minute())
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func kind(_ value: DependencyDiagnosticKind) -> String {
        switch value {
        case .nativeRuntime: String(localized: "Native Laufzeit", bundle: .main)
        case .nativeDelivery: String(localized: "Native Zustellung", bundle: .main)
        case .mailSource: String(localized: "Mailquelle", bundle: .main)
        case .companionRelay: String(localized: "Companion-Verbindung", bundle: .main)
        }
    }

    private func state(_ value: DependencyDiagnosticState) -> String {
        switch value {
        case .available: String(localized: "Verfügbar", bundle: .main)
        case .degraded: String(localized: "Eingeschränkt", bundle: .main)
        case .unavailable: String(localized: "Nicht verfügbar", bundle: .main)
        case .disabled: String(localized: "Nicht eingerichtet", bundle: .main)
        case .unknown: String(localized: "Unbekannt", bundle: .main)
        }
    }

    private func origin(_ value: DependencyDiagnosticSource) -> String {
        switch value {
        case .nativeProtocol: String(localized: "Quelle: natives Protokoll", bundle: .main)
        case .nativeReceipt: String(localized: "Quelle: nativer Versandbeleg", bundle: .main)
        case .mailReader: String(localized: "Quelle: bestehender Mailreader", bundle: .main)
        case .companionBridge: String(localized: "Quelle: bestehende Companion-Verbindung", bundle: .main)
        case .configuration: String(localized: "Quelle: Konfiguration", bundle: .main)
        }
    }

    static func nativeReason(_ row: DependencyDiagnosticRow) -> String? {
        guard [.nativeRuntime, .nativeDelivery].contains(row.key.kind) else { return nil }
        if row.reason == .invalidObservation {
            return String(
                localized: """
                Beleg, Zielbindung oder Zeitpunkt ist ungültig. \
                Prüfe den vorhandenen Laufbeleg und die angegebene Sitzung; nicht erneut senden.
                """,
                bundle: .main,
            )
        }
        if row.source == .nativeReceipt {
            if row.key.kind == .nativeRuntime {
                return String(
                    localized: """
                    Historische Zielbindung, keine aktuelle Laufzeitbeobachtung. \
                    Prüfe die native Verbindung der angegebenen Sitzung.
                    """,
                    bundle: .main,
                )
            }
            return nativeDeliveryReason(row.reason)
        }
        guard row.key.scopeID.hasPrefix("run."), row.reason == .missingObservation else { return nil }
        return String(
            localized: """
            Für diesen Lauf fehlt ein passender nativer Beleg. \
            Prüfe den Lauf und sein gespeichertes Ziel; nicht erneut senden.
            """,
            bundle: .main,
        )
    }

    private static func nativeDeliveryReason(_ reason: DependencyDiagnosticReason) -> String {
        switch reason {
        case .waiting:
            String(
                localized: """
                Der gespeicherte Versand wartet. \
                Prüfe die Freigabe und den aktuellen Zustand der gebundenen Sitzung.
                """,
                bundle: .main,
            )
        case .deliveryUnknown:
            String(
                localized: """
                Die Zustellung ist ungeklärt. \
                Gleiche den vorhandenen Beleg mit der gebundenen Sitzung ab; nicht erneut senden.
                """,
                bundle: .main,
            )
        default:
            String(
                localized: """
                Historischer Versandbeleg, keine aktuelle Verbindungsbestätigung. \
                Prüfe den aktuellen nativen Zustand der gebundenen Sitzung.
                """,
                bundle: .main,
            )
        }
    }

    private func reason(_ row: DependencyDiagnosticRow) -> String {
        if let native = Self.nativeReason(row) {
            return native
        }
        return reason(row.reason)
    }

    private func reason(_ value: DependencyDiagnosticReason) -> String {
        switch value {
        case .observed: String(localized: "Vom bestehenden Reader beobachtet.", bundle: .main)
        case .notConfigured: String(localized: "Für diese Auswahl nicht eingerichtet.", bundle: .main)
        case .accessDenied: String(localized: "Der Zugriff wurde verweigert.", bundle: .main)
        case .disconnected: String(localized: "Die Verbindung ist getrennt.", bundle: .main)
        case .waiting: String(localized: "Eine bestehende Anfrage wartet.", bundle: .main)
        case .deliveryUnknown: String(localized: "Die native Zustellung ist noch nicht belegt.", bundle: .main)
        case .missingObservation, .staleObservation, .invalidObservation, .conflictingObservations,
             .incompleteObservations: evidenceReason(value)
        }
    }

    private func evidenceReason(_ value: DependencyDiagnosticReason) -> String {
        switch value {
        case .missingObservation: String(localized: "Eine passende Beobachtung fehlt.", bundle: .main)
        case .staleObservation: String(localized: "Die Beobachtung ist nicht mehr aktuell.", bundle: .main)
        case .invalidObservation: String(localized: "Die Beobachtung ist nicht eindeutig gültig.", bundle: .main)
        case .conflictingObservations: String(localized: "Die Beobachtungen widersprechen sich.", bundle: .main)
        case .incompleteObservations: String(
                localized: "Die übergebenen Beobachtungen sind unvollständig.",
                bundle: .main,
            )
        default: String(localized: "Unbekannt", bundle: .main)
        }
    }
}
