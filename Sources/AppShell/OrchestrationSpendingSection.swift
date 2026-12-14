import CockpitInboxFeature
import CoreDomain
import PersistenceAPI
import SwiftUI

/// The saving mode as one setting (ADR 0057): the mode itself, the one worker profile, a one-off
/// approval and the per-project data class with its user release. Layout and the order tree follow in
/// a later package; this stays a plain settings section.
struct OrchestrationSpendingSection: View {
    @Binding var draft: OrchestrationSettings
    let projects: [PersistedProject]
    @State private var escalationReason = ""

    var body: some View {
        Section(String(localized: "Betriebsmodus", bundle: .main)) {
            Picker(String(localized: "Modus", bundle: .main), selection: Binding(
                get: { draft.effectiveSpendingMode }, set: { draft.spendingMode = $0 },
            )) {
                Text(String(localized: "Alltag", bundle: .main)).tag(SpendingMode.everyday)
                Text(String(localized: "Sparen", bundle: .main)).tag(SpendingMode.saving)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("orchestration.spending.mode")
            Text(explanation).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if draft.effectiveSpendingMode == .saving {
                profileRows
                escalationRows
            }
        }
        if draft.effectiveSpendingMode == .saving {
            OrchestrationSpendingProjectsSection(draft: $draft, projects: projects)
        }
    }

    private var explanation: String {
        draft.effectiveSpendingMode == .saving
            ? String(
                localized: """
                Nur das Profil startet neue Worker; teurere Modelle und nicht freigegebene Projektdaten \
                werden an Planung und Start abgelehnt. Der Modus schaltet sich nie selbst ein.
                """, bundle: .main,
            )
            : String(
                localized: "Alle Modelle und Anbieter wie bisher. Der Spar-Modus ist aus.", bundle: .main,
            )
    }

    @ViewBuilder
    private var profileRows: some View {
        if let profile = draft.workerProfile {
            LabeledContent(String(localized: "Profil", bundle: .main)) {
                Text("\(ExternalDelegationReceipt.SpendingRecord.profileTitle(profile)) · \(profile.effort)")
                    .textSelection(.enabled)
            }
            // The profile is data: the user sets the highest class, the data ceiling and the policy;
            // the start is refused above them (SPAR-AC-4, K6).
            Picker(String(localized: "Höchste Aufgabenklasse", bundle: .main), selection: Binding(
                get: { profile.maxTaskClass },
                set: { value in draft.workerProfile?.maxTaskClass = value },
            )) {
                ForEach(DelegationTaskClass.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            .accessibilityIdentifier("orchestration.spending.profile.class")
            Picker(String(localized: "Datengrenze", bundle: .main), selection: Binding(
                get: { profile.dataClassCeiling },
                set: { value in draft.workerProfile?.dataClassCeiling = value },
            )) {
                ForEach(ProjectDataClass.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            .accessibilityIdentifier("orchestration.spending.profile.ceiling")
            // The account rule is part of the profile and visible: a profile that never admits an
            // account is the reason a start is refused, and the user must see which rule applies
            // (review 5, blocker 1).
            Picker(String(localized: "Konto-Regel", bundle: .main), selection: Binding(
                get: { profile.accountFilter },
                set: { value in draft.workerProfile?.accountFilter = value },
            )) {
                Text(String(localized: "Abo-Konto", bundle: .main))
                    .tag(WorkerProfileAccountFilter.subscriptionOnly)
                Text(String(localized: "Nur kostenlose Modelle", bundle: .main))
                    .tag(WorkerProfileAccountFilter.freeOnly)
            }
            .accessibilityIdentifier("orchestration.spending.profile.account")
        } else {
            Text(String(localized: "Kein Profil bestätigt: kein günstiger Worker verfügbar.", bundle: .main))
                .foregroundStyle(.secondary)
        }
        HStack {
            Button(String(localized: "Vorschlag übernehmen", bundle: .main)) {
                draft.workerProfile = .suggested
            }
            if draft.workerProfile != nil {
                Button(String(localized: "Profil entfernen", bundle: .main)) { draft.workerProfile = nil }
            }
        }
        if let profile = draft.workerProfile, profile.dataPolicy == .unknown {
            Text(String(
                localized: "Die Datenpolicy dieses Profils ist nicht belegt; Starts bleiben gesperrt.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var escalationRows: some View {
        if let grant = draft.spendingEscalation, grant.isAvailable {
            LabeledContent(String(localized: "Einmalige Freigabe", bundle: .main)) {
                Text(grant.reason).textSelection(.enabled)
            }
            Button(String(localized: "Freigabe zurücknehmen", bundle: .main)) { draft.spendingEscalation = nil }
            Text(String(
                localized: "Gilt für genau einen teureren Lauf und wird mit Zeitstempel im Beleg verbraucht.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        } else {
            HStack {
                TextField(String(localized: "Grund der einmaligen Freigabe", bundle: .main), text: $escalationReason)
                Button(String(localized: "Einmalig erlauben", bundle: .main)) {
                    let reason = escalationReason.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !reason.isEmpty else { return }
                    draft.spendingEscalation = SpendingEscalationGrant(reason: reason)
                    escalationReason = ""
                }
                .disabled(escalationReason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}

/// The project's data class and the user's release for external providers in the saving mode (D2).
struct OrchestrationSpendingProjectsSection: View {
    @Binding var draft: OrchestrationSettings
    let projects: [PersistedProject]

    var body: some View {
        Section(String(localized: "Projektdaten im Spar-Modus", bundle: .main)) {
            if projects.isEmpty {
                Text(String(localized: "Keine Projekte registriert.", bundle: .main))
                    .foregroundStyle(.secondary)
            }
            ForEach(projects) { project in
                let entry = classification(project)
                Picker(project.name, selection: classBinding(project)) {
                    ForEach(ProjectDataClass.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                .accessibilityIdentifier("orchestration.spending.class." + project.id.rawValue.uuidString)
                Toggle(isOn: releaseBinding(project)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.name)
                        Text(entry.dataClass.rawValue + (entry.isReleased ? " · freigegeben" : " · gesperrt"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("orchestration.spending.release." + project.id.rawValue.uuidString)
            }
            Text(String(
                localized: """
                Ohne Freigabe startet in Kunden-, privaten, geheimen und unbekannten Projekten kein \
                externer Anbieter. Die Freigabe gilt nur für dieses Projekt und lässt sich jederzeit zurücknehmen.
                """, bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func classification(_ project: PersistedProject) -> ProjectDataClassification {
        draft.dataClassification(
            projectID: project.id.rawValue.uuidString, name: project.name,
            path: project.canonicalPath, groupName: project.groupName,
        )
    }

    /// The project's data class as the user sets it; a release stays when the class does not change.
    private func classBinding(_ project: PersistedProject) -> Binding<ProjectDataClass> {
        Binding(
            get: { classification(project).dataClass },
            set: { value in
                // Another class needs its own release: the old one was given for the old class only.
                var entries = draft.projectDataClasses ?? [:]
                entries[project.id.rawValue.uuidString.lowercased()] = classification(project).changingClass(to: value)
                draft.projectDataClasses = entries
            },
        )
    }

    private func releaseBinding(_ project: PersistedProject) -> Binding<Bool> {
        Binding(
            get: { classification(project).isReleased },
            set: { released in
                var entry = classification(project)
                entry.releasedAt = released ? Date() : nil
                entry.releaseReason = released ? "Nutzerfreigabe im Spar-Modus" : nil
                var entries = draft.projectDataClasses ?? [:]
                entries[project.id.rawValue.uuidString.lowercased()] = released ? entry : entry.revoked()
                draft.projectDataClasses = entries
            },
        )
    }
}
