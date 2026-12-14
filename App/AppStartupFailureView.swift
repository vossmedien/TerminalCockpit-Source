import AppKit
import AppShell
import Foundation
import SwiftUI

struct AppStartupFailureView: View {
    let issue: CockpitStartupIssue

    var body: some View {
        ContentUnavailableView {
            Label(issue.title, systemImage: "exclamationmark.lock")
        } description: {
            Text(issue.message)
        } actions: {
            VStack(spacing: 10) {
                Text("Nächster Schritt: \(issue.nextAction)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button(String(localized: "Diese Instanz schließen", bundle: .main)) {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .frame(minWidth: 520, minHeight: 320)
        .padding(32)
    }
}
