import CompanionAPI
import SwiftUI

/// "Mitteilungen": what the Mac filed for the user. Completions, reports and the history are in the
/// dashboard.
struct InboxTabView: View {
    @Environment(CompanionRouter.self) private var router
    @Environment(CompanionSync.self) private var sync

    var body: some View {
        CompanionInboxView { event in
            if let sessionID = event.sessionID {
                router.openedSessionID = sessionID
            }
        }
        .navigationTitle("Mitteilungen")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    CompanionSystemNotificationsView(
                        currentQuestion: { sync.questions[$0] }, openQuestion: { router.answeringQuestionID = $0 },
                    )
                    .signalList()
                } label: {
                    Label("Systemmitteilungen", systemImage: "app.badge")
                }
                .accessibilityIdentifier("inbox.system")
            }
        }
        .accessibilityIdentifier("inbox.screen")
    }
}
