import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation
import RemoteSessionHostAdapter

/// A remote worker's commits that did not reach its branch on this Mac (ADR 0063): the worker switched
/// its remote worktree to another branch, or rewrote its branch (amend, rebase). The way back keeps
/// such a tip under `refs/cockpit/remote/<site>/<branch>` and the session that delegated the worker
/// gets one note from it, with the ref to take the commits from. Before, only the log knew.
enum CockpitRemoteReturnNotice {
    /// Evaluated by both launch paths before a site is asked, so the receiver is set once per app run.
    static let installed: Void = RemoteReturnNotices.deliver { notice in
        Task { @MainActor in
            let worker = SessionID(rawValue: notice.tileID)
            guard let link = CockpitWorkerLinks.shared.links[worker] else {
                CockpitRemoteWorkers.logger.error("return notice of \(notice.tileID, privacy: .public): no delegation")
                return
            }
            let request = request(notice, link: link)
            Task.detached(priority: .utility) {
                do {
                    try DelegationInbox.standard.submit(request)
                } catch {
                    CockpitRemoteWorkers.logger.error("return notice \(request.id, privacy: .public) not written")
                }
            }
        }
    }

    /// One note per notice content: a relaunch that sees the same state again writes the same file.
    static func request(_ notice: RemoteReturnNotice, link: WorkerLink) -> SessionNoteRequest {
        let worker = notice.tileID.uuidString
        let state = [notice.head ?? "", notice.divergedTip ?? ""].joined(separator: "\u{0}")
        let digest = SHA256.hash(data: Data(state.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return SessionNoteRequest(
            id: "remote-return-" + worker.lowercased() + "-" + digest,
            senderID: worker, targetID: link.parent.rawValue.uuidString,
            text: text(notice, delegationID: link.delegationID),
            hints: .init(sessionID: worker, processAncestors: [], accountID: nil, workingDirectory: link.worktree),
        )
    }

    static func text(_ notice: RemoteReturnNotice, delegationID: String) -> String {
        var lines = ["Cockpit: Rückweg von \(notice.site) für Delegation \(delegationID)."]
        if let head = notice.head {
            lines.append(
                isPlain(head)
                    ? """
                    Der Worker steht dort auf Branch \(head) statt \(notice.branch). Dessen Commits liegen hier \
                    unter \(notice.savedReference(head)).
                    """
                    : """
                    Der Worker steht dort auf einem Branch mit Sonderzeichen im Namen statt auf \(notice.branch). \
                    Dessen Commits liegen hier unter refs/cockpit/remote/\(notice.site)/ (git for-each-ref zeigt den \
                    Namen; nicht ungeprüft in eine Shell übernehmen).
                    """,
            )
        }
        if let tip = notice.divergedTip {
            lines.append(
                """
                Branch \(notice.branch) wurde dort umgeschrieben (Tip \(tip.prefix(9))) und setzt den Stand hier \
                nicht fort. Der Tip liegt hier unter \(notice.savedReference(notice.branch)).
                """,
            )
        }
        lines.append(
            """
            Der lokale Branch \(notice.branch) bleibt unverändert. Zum Übernehmen im Projekt-Repository: \
            git branch <name> <ref>, danach diesen Branch einreihen.
            """,
        )
        return lines.joined(separator: "\n")
    }

    /// The branch name comes from the other Mac and the lead may paste the ref into a shell: only a
    /// name of plain characters is written out.
    static func isPlain(_ branch: String) -> Bool {
        branch.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./+".contains($0)) }
    }
}
