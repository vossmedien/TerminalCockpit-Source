import CockpitInboxFeature
import SwiftUI

/// "Alles stoppen" (toolbar, ⌘⇧. and the bulk sheet) asks first while sessions work: on 17.10.
/// one press stopped 43 working sessions without a question. With nothing at work it stops at once.
@MainActor
@Observable
final class CockpitGlobalStopConfirmation {
    /// Where the question shows: a sheet covers the window, so the bulk sheet asks itself.
    enum Source { case window, bulkSheet }

    struct Pending {
        let source: Source
        let working: Int
        let confirm: @MainActor () -> Void
    }

    static let shared = CockpitGlobalStopConfirmation()
    var pending: Pending?

    nonisolated static func needsConfirmation(working: Int, alreadyStopping: Bool) -> Bool {
        working > 0 && !alreadyStopping
    }
}

struct GlobalStopConfirmationPresentation: ViewModifier {
    let source: CockpitGlobalStopConfirmation.Source
    @State private var center = CockpitGlobalStopConfirmation.shared

    func body(content: Content) -> some View {
        content.confirmationDialog(
            String(localized: "Alles stoppen?", bundle: .main),
            isPresented: Binding(get: { center.pending?.source == source }, set: { shown in
                if !shown, center.pending?.source == source {
                    center.pending = nil
                }
            }),
            titleVisibility: .visible,
            presenting: center.pending,
        ) { pending in
            Button(
                String(localized: "\(pending.working) arbeitende Sessions stoppen", bundle: .main), role: .destructive,
            ) {
                center.pending = nil
                pending.confirm()
            }
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { center.pending = nil }
        } message: { pending in
            Text(String(
                localized: "\(pending.working) Sessions arbeiten gerade. Neue Starts bleiben danach gesperrt.",
                bundle: .main,
            ))
        }
    }
}
