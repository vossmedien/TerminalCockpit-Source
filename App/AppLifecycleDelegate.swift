import AppKit
import AppShell
import Foundation

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    static var prepareForTermination: (@MainActor () async -> Void)?
    private let termination = CockpitTerminationGate()

    /// Folders handed to the app (Dock, Finder "Open With", `open -a`) become projects.
    func application(_: NSApplication, open urls: [URL]) {
        NotificationCenter.default.post(name: CockpitExternalOpen.foldersNotification, object: nil, userInfo: [
            CockpitExternalOpen.urlsKey: urls,
        ])
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A repeated quit is not rejected: it skips the rest of the preparation and quits now.
        if termination.hasBegun {
            termination.abandon()
            return .terminateNow
        }
        guard let prepare = Self.prepareForTermination else { return .terminateNow }
        termination.begin(prepare: prepare) {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
