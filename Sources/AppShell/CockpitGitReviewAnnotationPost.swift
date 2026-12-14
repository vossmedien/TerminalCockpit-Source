import BoardFeature
import CoreDomain
import Foundation

/// Remembers posted annotation comments across launches (`BoardAnnotationLedger`); keys are hashes.
struct UserDefaultsBoardAnnotationLedger: BoardAnnotationLedger, @unchecked Sendable {
    private static let storeKey = "board.diffAnnotationKeys"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
    }

    func contains(_ key: String) async -> Bool {
        (defaults.stringArray(forKey: Self.storeKey) ?? []).contains(key)
    }

    func record(_ key: String) async {
        // Ceiling: keeps the newest 500 keys; an older repeat would be posted again.
        let keys = (defaults.stringArray(forKey: Self.storeKey) ?? []) + [key]
        defaults.set(Array(keys.suffix(500)), forKey: Self.storeKey)
    }
}

extension CockpitRootView {
    /// After the handback was accepted: when the session's delegation is bound to a board issue, the same
    /// notes go to that issue once (paths, lines and user text only). Without a binding nothing happens.
    func postDiffAnnotationsToIssue(_ annotations: [BoardDiffAnnotation], sessionID: String) async -> String? {
        guard !annotations.isEmpty, let adapter = CockpitBoardComposition.shared.connectedAdapter,
              let reference = BoardWorkflow.issue(
                  forSession: sessionID, in: CockpitBoardOverviewSource.shared.entries.map(\.item),
              ) else { return nil }
        do {
            try await BoardWorkflow(board: adapter).commentDiffAnnotations(
                on: reference, annotations: annotations, ledger: UserDefaultsBoardAnnotationLedger(),
            )
            return nil
        } catch {
            return String(
                localized: "Handback gesendet, Issue-Kommentar fehlgeschlagen: \(error.localizedDescription)",
                bundle: .main,
            )
        }
    }
}
