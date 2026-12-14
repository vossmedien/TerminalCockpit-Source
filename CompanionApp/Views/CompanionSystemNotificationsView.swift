import CompanionAPI
import SwiftUI
import UIKit
import UserNotifications

/// This list uses exactly the OS occurrences counted on the Home Screen, independently of inbox read state.
struct CompanionSystemNotificationsView: View {
    let currentQuestion: @MainActor (String) -> CompanionQuestion?
    let openQuestion: @MainActor (String) -> Void
    @State private var delivered: [UNNotification] = []
    @State private var clearing: [UNNotification] = []
    @State private var confirmsClear = false
    @State private var badgeFailed = false

    private var notices: [UNNotification] {
        var unique: [String: UNNotification] = [:]
        for notice in delivered {
            guard !CompanionNotificationReconciliation.isUnbound(notice.request.content),
                  let id = CompanionNotificationReconciliation.occurrence(of: notice.request.content) else { continue }
            if let old = unique[id], old.date >= notice.date {
                continue
            }
            unique[id] = notice
        }
        return unique.values.sorted { $0.date > $1.date }
    }

    var body: some View {
        List {
            Section {
                Text("\(notices.count) zugestellte Systemmitteilungen")
                if badgeFailed {
                    Text("App-Symbol noch nicht aktualisiert. Zum Abgleichen nach unten ziehen.")
                        .foregroundStyle(Theme.paper)
                }
                Button("Systemliste leeren", systemImage: "tray") {
                    clearing = delivered.filter {
                        !CompanionNotificationReconciliation.isUnbound($0.request.content)
                            && CompanionNotificationReconciliation.occurrence(of: $0.request.content) != nil
                    }
                    confirmsClear = true
                }
                .disabled(notices.isEmpty)
            } footer: {
                Text(
                    """
                    Entfernt nur die hier gezeigten Systemmitteilungen. Rückfragen und Aufträge \
                    bleiben offen; die Mitteilungshistorie bleibt erhalten.
                    """,
                )
            }
            ForEach(notices, id: \.request.identifier) { notice in
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: notice.request.content.title).font(.headline)
                    Text(verbatim: notice.request.content.body).textSelection(.enabled)
                    Text(notice.date, style: .date).font(.caption).foregroundStyle(.secondary)
                    if let id = notice.request.content.userInfo[CompanionNotificationCategories.questionKey] as? String,
                       let occurrence = CompanionNotificationReconciliation.occurrence(of: notice.request.content),
                       matchesQuestion(id, occurrence: occurrence) {
                        Button("Rückfrage öffnen") {
                            guard matchesQuestion(id, occurrence: occurrence) else { return }
                            openQuestion(id)
                        }
                    }
                    Button("Aus Systemliste entfernen") {
                        let occurrence = CompanionNotificationReconciliation.occurrence(of: notice.request.content)
                        remove(delivered.filter {
                            CompanionNotificationReconciliation.occurrence(of: $0.request.content) == occurrence
                        })
                    }
                }
            }
        }
        .navigationTitle("Systemmitteilungen")
        .task { delivered = await UNUserNotificationCenter.current().deliveredNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: CompanionNotificationBadge.didReconcile)) { _ in
            Task { delivered = await UNUserNotificationCenter.current().deliveredNotifications() }
        }
        .refreshable {
            delivered = await UNUserNotificationCenter.current().deliveredNotifications()
            badgeFailed = await !(CompanionNotificationBadge.reconcile())
        }
        .confirmationDialog("Systemmitteilungen entfernen?", isPresented: $confirmsClear) {
            Button("Gezeigte Systemmitteilungen entfernen", role: .destructive) { remove(clearing) }
        } message: {
            Text("Nur die Systemliste wird bereinigt. Offene Fragen und die Historie bleiben erhalten.")
        }
    }

    private func matchesQuestion(_ id: String, occurrence: String) -> Bool {
        guard let question = currentQuestion(id) else { return false }
        return CompanionNotificationPrivacy.occurrenceID(question) == occurrence
    }

    private func remove(_ captured: [UNNotification]) {
        let ids = Set(captured.map(\.request.identifier))
        Task {
            badgeFailed = await !(CompanionNotificationBadge.dismiss(captured))
            delivered.removeAll { ids.contains($0.request.identifier) }
        }
    }
}
