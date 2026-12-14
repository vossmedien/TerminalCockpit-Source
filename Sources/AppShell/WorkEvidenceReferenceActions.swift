import CockpitInboxFeature
import MacIntegration

/// Composition for explicit reference actions; views do not resolve or access files.
@MainActor
struct WorkEvidenceReferenceActions {
    enum Action: Equatable {
        case openWeb, revealFile
    }

    let action: (String) -> Action?
    let perform: (String) -> Void

    static var live: Self {
        let opener = WorkEvidenceReferenceOpener()
        return Self(action: { reference in
            switch WorkEvidenceReferenceOpener.destination(for: reference) {
            case .web: .openWeb
            case .localFile: .revealFile
            case nil: nil
            }
        }, perform: { opener.open($0) })
    }
}
