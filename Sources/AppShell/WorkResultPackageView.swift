import CockpitInboxFeature
import CoreDomain
import DesignSystem
import ProjectFeature
import SwiftUI

/// Shared rendering of retained evidence pointers: every row is a `WorkEvidenceLinkView`, so a
/// reference offers the same action wherever it appears. Nothing here resolves or checks files.
struct WorkEvidenceReferenceList: View {
    struct Row: Equatable, Identifiable {
        let id: Int
        let reference: String
        let action: WorkEvidenceReferenceActions.Action?
    }

    let references: [String]
    let actions: WorkEvidenceReferenceActions

    var rows: [Row] {
        references.enumerated().map { Row(id: $0.offset, reference: $0.element, action: actions.action($0.element)) }
    }

    var body: some View {
        ForEach(rows) { row in
            WorkEvidenceLinkView(reference: row.reference, actions: actions)
        }
    }
}

/// Displays a bound result; references open only through explicit injected user actions.
struct WorkResultPackageView: View {
    let result: WorkResultPackage
    var referenceActions: WorkEvidenceReferenceActions = .live
    @Environment(\.presentationRoot) private var documentRoot
    @State private var selectedDocument: DocumentSelection?

    private struct DocumentSelection: Identifiable {
        let id = UUID()
        let reference: String
        let root: URL?
    }

    static func canRead(_ artifact: WorkResultArtifact) -> Bool {
        artifact.kind == .localFile && PresentationReadRequest.isMarkdownReference(artifact.reference)
    }

    static func sourceList(
        _ result: WorkResultPackage, actions: WorkEvidenceReferenceActions,
    ) -> WorkEvidenceReferenceList {
        WorkEvidenceReferenceList(references: result.sourceReferences, actions: actions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(String(localized: "Nativer Ergebnisbeleg", bundle: .main)).font(.caption.weight(.semibold))
            Text(status).font(.caption)
            Text(coverage).font(.caption).foregroundStyle(.secondary)
            if result.answerIsClipped {
                Text(String(localized: "Der Antwortauszug ist gekürzt.", bundle: .main))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let answer = result.answerExcerpt {
                ScrollView {
                    Text(answer).font(.caption).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 240)
            }
            provenance
            references
        }
        .accessibilityIdentifier("workResult.package")
        .cockpitSheet(item: $selectedDocument) { selection in
            PresentationReaderView(model: PresentationReaderModel(
                reference: selection.reference, root: selection.root,
            ))
        }
    }

    private var provenance: some View {
        DisclosureGroup(String(localized: "Quelle und Zuordnung", bundle: .main)) {
            VStack(alignment: .leading, spacing: 3) {
                detail(String(localized: "Auftragsstand", bundle: .main), String(result.source.workPackageRevision))
                detail(String(localized: "Account", bundle: .main), result.source.target.accountID.rawValue.uuidString)
                detail(String(localized: "Projekt", bundle: .main), result.source.target.projectID.rawValue.uuidString)
                detail(String(localized: "Session", bundle: .main), result.source.target.sessionID.rawValue.uuidString)
                detail(String(localized: "Laufzeit", bundle: .main), runtimeSource)
                detail(String(localized: "Thread", bundle: .main), result.source.threadID)
                detail(String(localized: "Turn", bundle: .main), result.source.turnID)
                detail(String(localized: "Versandbeleg", bundle: .main), result.source.receiptID.uuidString)
                Text(result.source.observedAt, format: .dateTime.day().month().year().hour().minute())
            }.font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
        }.font(.caption)
    }

    private var runtimeSource: String {
        let target = result.source.target
        guard let revision = target.runtimeRevision, !revision.isEmpty else { return target.engineIdentifier }
        return "\(target.engineIdentifier) · \(revision)"
    }

    @ViewBuilder
    private var references: some View {
        Text(String(localized: """
        Quellen und Belege stammen aus dem gespeicherten Paket; \
        Dateiexistenz und Inhalt bleiben ungeprüft.
        """, bundle: .main))
            .font(.caption).foregroundStyle(.secondary)
        if !result.sourceReferences.isEmpty {
            DisclosureGroup(String(localized: "Ergebnisquellen", bundle: .main)) {
                Self.sourceList(result, actions: referenceActions)
            }
        }
        if !result.artifacts.isEmpty {
            DisclosureGroup(String(localized: "Ergebnisartefakte", bundle: .main)) {
                ForEach(Array(result.artifacts.enumerated()), id: \.offset) { _, artifact in
                    VStack(alignment: .leading, spacing: 2) {
                        WorkEvidenceLinkView(reference: artifact.reference, actions: referenceActions)
                        if Self.canRead(artifact) {
                            Button("Dokument lesen") {
                                selectedDocument = DocumentSelection(
                                    reference: artifact.reference, root: documentRoot.resolve(result.source),
                                )
                            }
                            .accessibilityIdentifier("workResult.readDocument")
                        }
                        if let summary = artifact.summary {
                            Text(summary).textSelection(.enabled)
                        }
                        Text(artifact.recordedAt, format: .dateTime.day().month().year().hour().minute())
                            .foregroundStyle(.secondary)
                    }.font(.caption)
                }
            }
        }
        if result.referencesAreClipped {
            Text(String(localized: "Die angezeigten Quellen und Artefakte sind begrenzt.", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).frame(width: 85, alignment: .leading)
            Text(value)
        }
    }

    private var status: String {
        switch result.nativeStatus {
        case .inProgress: String(localized: "Der native Turn läuft.", bundle: .main)
        case .completed: String(localized: "Nativer Turn beendet; fachliche Abnahme bleibt separat.", bundle: .main)
        case .interrupted: String(localized: "Der native Turn wurde unterbrochen.", bundle: .main)
        case .failed: String(localized: "Der native Turn ist fehlgeschlagen.", bundle: .main)
        case .unknown: String(localized: "Der native Ergebnisstatus ist unbekannt.", bundle: .main)
        }
    }

    private var coverage: String {
        switch result.answerCoverage {
        case .explicitFinal: String(localized: "Explizite Abschlussantwort", bundle: .main)
        case .legacyUnphased: String(localized: "Antwort ohne native Phasenangabe", bundle: .main)
        case .none: String(localized: "Kein Antwortauszug vorhanden", bundle: .main)
        case .missing: String(localized: "Der zugeordnete Turn wurde nicht gefunden.", bundle: .main)
        case .searchLimited: String(localized: "Die native Ergebnissuche hat ihre Grenze erreicht.", bundle: .main)
        }
    }
}
