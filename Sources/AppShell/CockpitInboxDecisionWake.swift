import CockpitInboxFeature
import Foundation
import InstructionFeature

/// Wakes the Inbox loop when an MCP caller queues an action on the decision desk
/// (`cockpit_lead_decision`, `cockpit_inbox_action`). The app writes the same folder itself
/// (`decisions.json`, claims, receipts), so a change wakes only when an unclaimed request waits;
/// otherwise every pass would wake the next one.
enum CockpitInboxDecisionWake {
    static func watch() async {
        let desk = InboxDecisionDesk(inbox: .standard)
        let directory = desk.directory
        guard await (try? Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }.value) != nil else { return }
        let monitor = InstructionDirectoryMonitor(paths: [directory.path])
        defer { monitor.cancel() }
        for await _ in monitor.events() {
            guard !Task.isCancelled else { return }
            let waiting = await Task.detached(priority: .utility) { !desk.queued().isEmpty }.value
            if waiting {
                await CockpitInboxWake.shared.signal()
            }
        }
    }
}
