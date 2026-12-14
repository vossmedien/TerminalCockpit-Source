import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

/// Which start statuses the user closed. The closing outlived neither a project switch nor a restart
/// while it lived in the view: the failed start of a closed notice came back (16.11.2026). A new phase,
/// attempt or detail of the same request is a new status and shows again; starts end in any order, so
/// each request keeps its own closed status instead of a "newest" rule.
@MainActor @Observable
final class NewSessionStartDismissals {
    static let shared = NewSessionStartDismissals()
    static let key = "cockpit.notices.closed-session-starts"
    static let seededKey = "cockpit.notices.seeded-session-start-projects"
    /// Requests whose closing is kept; failed starts stay in the chat for good, a few per day.
    static let limit = 2000

    /// Request ID → the status key it was closed with.
    private(set) var closed: [String: String]
    /// Projects whose starts from before this notice stack were taken as seen.
    private(set) var seeded: Set<String>
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        closed = Dictionary(
            (defaults.stringArray(forKey: Self.key) ?? []).compactMap { entry in
                entry.firstIndex(of: "=").map { (String(entry[..<$0]), String(entry[entry.index(after: $0)...])) }
            },
            uniquingKeysWith: { _, last in last },
        )
        seeded = Set(defaults.stringArray(forKey: Self.seededKey) ?? [])
    }

    static func key(_ request: OrchestrationChatMessage) -> String {
        let start = request.sessionStart
        return [
            start?.phase.rawValue ?? "-", start?.attemptID?.uuidString ?? "-",
            CockpitNotificationLedger.digest(start?.detail ?? ""),
        ].joined(separator: "|")
    }

    private static func project(_ request: OrchestrationChatMessage) -> String {
        request.sessionStart?.projectID.rawValue.uuidString ?? "-"
    }

    private static func hasEnded(_ request: OrchestrationChatMessage) -> Bool {
        [.succeeded, .failed, .unknown].contains(request.sessionStart?.phase)
    }

    func isDismissed(_ request: OrchestrationChatMessage) -> Bool {
        closed[request.id.uuidString] == Self.key(request)
    }

    func dismiss(_ request: OrchestrationChatMessage) {
        dismiss([request])
    }

    /// Every start the user has not closed. Ended starts of a project not yet seeded stay hidden, so
    /// the first launch with the stack does not raise every failure kept in the chat.
    func visible(_ requests: [OrchestrationChatMessage]) -> [OrchestrationChatMessage] {
        requests.filter { request in
            !isDismissed(request) && (seeded.contains(Self.project(request)) || !Self.hasEnded(request))
        }
    }

    /// Takes the ended starts of each project seen for the first time as already read.
    func seed(_ requests: [OrchestrationChatMessage]) {
        let fresh = Set(requests.map(Self.project)).subtracting(seeded)
        guard !fresh.isEmpty else { return }
        dismiss(requests.filter { fresh.contains(Self.project($0)) && Self.hasEnded($0) })
        seeded.formUnion(fresh)
        defaults.set(Array(seeded), forKey: Self.seededKey)
    }

    private func dismiss(_ requests: [OrchestrationChatMessage]) {
        var stored = (defaults.stringArray(forKey: Self.key) ?? []).filter { entry in
            !requests.contains { entry.hasPrefix($0.id.uuidString + "=") }
        }
        for request in requests {
            closed[request.id.uuidString] = Self.key(request)
            stored.append(request.id.uuidString + "=" + Self.key(request))
        }
        defaults.set(Array(stored.suffix(Self.limit)), forKey: Self.key)
    }
}

extension NewSessionStartFailurePresentation {
    var rank: CockpitNoticeRank {
        switch phase {
        case .failed: .error
        case .succeeded: .success
        default: .hint
        }
    }
}

/// A start of a new session as a notice of the bottom stack; its details open beside it.
struct NewSessionStartNotice: View {
    let request: OrchestrationChatMessage
    let retry: (UUID) -> Void
    @State private var showsDetails = false
    @State private var contentHeight: CGFloat = 240

    var body: some View {
        let presentation = NewSessionStartFailurePresentation(request.sessionStart)
        CockpitSignalNotice(
            rank: presentation.rank, context: request.sessionStart?.projectName, title: presentation.title,
            message: presentation.phase == .failed || presentation.phase == .unknown ? presentation.summary : nil,
            isWorking: presentation.isWorking,
            actions: presentation.canRetry
                ? [CockpitNoticeAction(String(localized: "Start erneut prüfen", bundle: .main)) { retry(request.id) }]
                : [],
            dismiss: { NewSessionStartDismissals.shared.dismiss(request) },
            details: {
                Button(String(localized: "Details", bundle: .main)) { showsDetails = true }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .font(.caption)
                    .cockpitPopover(isPresented: $showsDetails) { details(presentation) }
            },
        )
    }

    private func details(_ presentation: NewSessionStartFailurePresentation) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: request.sessionStart?.projectName ?? "").font(.subheadline)
                    .foregroundStyle(CockpitSignal.secondary)
                Label(presentation.title, systemImage: presentation.symbol).font(.headline)
                Text(verbatim: presentation.summary)
                if let nextStep = presentation.nextStep {
                    Text(verbatim: nextStep).foregroundStyle(CockpitSignal.secondary)
                }
                DisclosureGroup(String(localized: "Technische Details", bundle: .main)) {
                    NewSessionStartTechnicalDetails(request: request, presentation: presentation)
                }
            }
            .textSelection(.enabled).padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(width: 480, height: min(contentHeight, 440))
    }
}

private struct NewSessionStartTechnicalDetails: View {
    let request: OrchestrationChatMessage
    let presentation: NewSessionStartFailurePresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Auftrags-ID").font(.caption.bold())
            Text(verbatim: request.id.uuidString).font(.caption.monospaced())
            Text("Status").font(.caption.bold())
            Text(verbatim: presentation.title).font(.caption)
            if let intake = request.sessionStart {
                if let attempt = intake.attemptID {
                    Text("Startversuch").font(.caption.bold())
                    Text(verbatim: attempt.uuidString).font(.caption.monospaced())
                }
                if let account = intake.accountID {
                    Text("Gewähltes Konto").font(.caption.bold())
                    Text(verbatim: account.rawValue.uuidString).font(.caption.monospaced())
                }
                if let manual = intake.manual {
                    Text(verbatim: manual.model + " · " + manual.reasoning).font(.caption)
                }
                Text(verbatim: intake.projectPath).font(.caption)
            }
            Text("Originalmeldung").font(.caption.bold())
            Text(verbatim: presentation.originalDetail).font(.caption)
            Text("Originalauftrag").font(.caption.bold())
            Text(verbatim: request.text).font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }
}
