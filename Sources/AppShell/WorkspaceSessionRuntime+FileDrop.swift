import Foundation
import OSLog
import TerminalAPI

extension WorkspaceSessionRuntime {
    func insertDroppedFilePaths(_ urls: [URL]) -> Bool {
        guard lifecycle.isRunning, let text = TerminalFileDropPayload.text(for: urls) else {
            terminalDropLogger.notice("drop payload rejected count=\(urls.count, privacy: .public)")
            return false
        }
        CockpitAccountWorkReserve.shared.inputFeedback[sessionID] = nil
        do {
            try lifecycle.sendPastedText(text)
            lifecycle.focus()
            return true
        } catch {
            if CockpitAccountWorkReserve.shared.inputFeedback[sessionID] == nil {
                CockpitAccountWorkReserve.shared.inputFeedback[sessionID] = String(
                    localized: "Einfügen nicht abgeschlossen. Terminal und Kontingentfreigabe prüfen.", bundle: .main,
                )
            }
            terminalDropLogger.error("drop send failed \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
