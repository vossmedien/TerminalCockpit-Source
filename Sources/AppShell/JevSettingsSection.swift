import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// "Jev" in the settings: opt-in globally and per project, the emergency stop, which sites act and the
/// shadow evaluation their thresholds come from.
struct JevSettingsSection: View {
    @State private var jev = CockpitJev.shared

    var body: some View {
        Section {
            LabeledContent(String(localized: "Jev als erste Entscheidungsinstanz", bundle: .main)) {
                JevRunStatePicker(jev: jev)
            }
            Text(String(
                localized: """
                Ziel, Bildschirmende und letzte Nachricht der freigegebenen Projekte gehen gekürzt und ohne \
                erkannte Geheimnisse an OpenRouter/TypeSafe. Ohne Jev gilt das heutige Verhalten.
                """,
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
            Toggle(String(localized: "Notaus: Jev sofort stoppen", bundle: .main), isOn: binding(\.emergencyStop))
                .tint(CockpitSignal.actionText)
            status
            projects
            ForEach(DecisionSite.allCases, id: \.self) { site in
                JevSiteRow(jev: jev, site: site)
            }
        } header: {
            Text("Jev")
        }
        .task { await jev.refreshKeyStatus() }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 2) {
            if jev.hasKey == false {
                Label(
                    String(localized: "Kein OpenRouter-Schlüssel im Schlüsselbund.", bundle: .main),
                    systemImage: "key.slash",
                ).foregroundStyle(CockpitSignal.workingText)
            }
            if let failure = jev.failure {
                Label(
                    String(localized: "Jev antwortet nicht (\(failure)); heutiges Verhalten gilt.", bundle: .main),
                    systemImage: "exclamationmark.triangle",
                ).foregroundStyle(CockpitSignal.workingText)
            }
            Text(String(
                localized: "Heute \(jev.callsToday) Urteile, \(JevUsageRow.dollars(jev.costToday))",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var projects: some View {
        DisclosureGroup(projectsTitle) {
            Toggle(String(localized: "Alle Projekte, auch Kundenprojekte", bundle: .main), isOn: binding(\.allProjects))
            ForEach(jev.knownProjects.union(jev.settings.projects).sorted(), id: \.self) { project in
                Toggle(project, isOn: Binding(
                    get: { jev.settings.projects.contains(project) },
                    set: { isOn in
                        jev.update { settings in
                            if isOn {
                                settings.projects.insert(project)
                            } else {
                                settings.projects.remove(project)
                            }
                        }
                    },
                ))
                .disabled(jev.settings.allProjects)
            }
        }
    }

    private var projectsTitle: String {
        jev.settings.allProjects
            ? String(localized: "Projekte (alle)", bundle: .main)
            : String(localized: "Projekte (\(jev.settings.projects.count))", bundle: .main)
    }

    private func binding(_ keyPath: WritableKeyPath<DecisionSettings, Bool>) -> Binding<Bool> {
        Binding(get: { jev.settings[keyPath: keyPath] }, set: { value in jev.update { $0[keyPath: keyPath] = value } })
    }
}

/// One decision site: shadow or live, its threshold, and the hit rate per confidence band.
struct JevSiteRow: View {
    let jev: CockpitJev
    let site: DecisionSite
    static let targetHitRate = 0.95

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(
                get: { jev.settings.liveSites.contains(site) },
                set: { isOn in
                    jev.update { settings in
                        if isOn {
                            settings.liveSites.insert(site)
                        } else {
                            settings.liveSites.remove(site)
                        }
                    }
                },
            )) {
                Text(String(localized: "\(CockpitJev.siteTitle(site)) im Steuermodus erlauben", bundle: .main))
            }
            let threshold = jev.settings.threshold(for: site).formatted(.number.precision(.fractionLength(2)))
            Text(String(localized: "Schwelle \(threshold)", bundle: .main)).font(.caption)
            if let stats = jev.evaluation.sites[site] {
                Text(Self.summary(stats)).font(.caption).foregroundStyle(.secondary)
                Text(Self.bands(stats)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if site == .sessionState {
                    Text(String(
                        localized: """
                        Vergleich mit Orchestrator-Entscheidungen (Proxy), keine gemessene Zustandsgenauigkeit. \
                        Der Altbestand ist nicht validiert und bleibt erhalten; daraus wird keine Schwelle kalibriert.
                        """,
                        bundle: .main,
                    ))
                    .font(.caption).foregroundStyle(.secondary)
                }
                if site != .sessionState, let calibrated = stats.calibratedThreshold(target: Self.targetHitRate),
                   calibrated != jev.settings.threshold(for: site) {
                    Button(String(
                        localized: "Kalibrierte Schwelle \(calibrated.formatted()) übernehmen",
                        bundle: .main,
                    )) { jev.update { $0.thresholds[site] = calibrated } }
                        .buttonStyle(CockpitSignalCapsuleButtonStyle())
                }
            } else {
                Text(String(localized: "Noch keine Urteile.", bundle: .main)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    static func summary(_ stats: DecisionEvaluation.Site) -> String {
        let rate = stats.hitRate.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "–"
        let baseline = stats.baselineHitRate.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "–"
        if stats.site == .sessionState {
            return String(
                localized: """
                \(stats.calls) Urteile, \(stats.settled) Proxy-Vergleiche: Jev \(rate), heutige Regel \(baseline)
                """,
                bundle: .main,
            )
        }
        return String(
            localized: "\(stats.calls) Urteile, \(stats.settled) mit Ausgang: Jev \(rate), heutige Regel \(baseline)",
            bundle: .main,
        )
    }

    static func bands(_ stats: DecisionEvaluation.Site) -> String {
        stats.bands.filter { $0.total > 0 }.map { band in
            let rate = band.hitRate.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "–"
            return "≥\(band.lowerBound.formatted()): \(band.hits)/\(band.total) (\(rate))"
        }.joined(separator: " · ")
    }
}
