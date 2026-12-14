import CloudKitCompanionAdapter
import CompanionAPI
import Observation
import SwiftUI
import UIKit
import UserNotifications

@main
struct CockpitCompanionApp: App {
    @UIApplicationDelegateAdaptor(CompanionAppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(CompanionEnvironment.shared.sync)
                .environment(CompanionEnvironment.shared.commands)
                .environment(CompanionEnvironment.shared.router)
                .environment(CompanionEnvironment.shared)
                .task(id: scenePhase == .active ? CompanionEnvironment.shared.connectionRevision : nil) {
                    guard scenePhase == .active else { return }
                    UIApplication.shared.registerForRemoteNotifications()
                    await CompanionEnvironment.shared.refreshPairingStatus()
                    guard !Task.isCancelled else { return }
                    await CompanionEnvironment.shared.runForegroundRefresh()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        CompanionEnvironment.shared.endPresence()
                    }
                }
        }
    }
}

/// The app's object graph, shared with the notification delegate that may run before any scene.
@MainActor
@Observable
final class CompanionEnvironment {
    static let shared = CompanionEnvironment()
    private(set) var sync: CompanionSync
    private(set) var commands: CompanionCommands
    private(set) var connectionRevision = UUID()
    @ObservationIgnored var didApplyRequestedSessionRoute = false
    private(set) var confirmedPairID: UUID?
    /// Whether this iPhone holds a confirmed pair; nil until checked, so nothing is claimed early.
    private(set) var hasActivePair: Bool?
    let router = CompanionRouter()
    /// The direct lane beside iCloud and the transport it feeds (ADR 0064, point 8); none in the demo.
    let lane = CompanionLane()
    @ObservationIgnored private(set) var laneTransport: CompanionLaneTransport?
    @ObservationIgnored private var typingObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var lastComposingSignal = Date.distantPast

    private init() {
        #if DEBUG
            if CompanionRouter.isDemo {
                let defaults = UserDefaults(suiteName: "companion.demo") ?? .standard
                defaults.removePersistentDomain(forName: "companion.demo")
                #if targetEnvironment(simulator)
                    UserDefaults.standard.removeObject(forKey: CompanionSnoozes.key)
                #endif
                let transport = CompanionDemoTransport(
                    holdsUploads: ProcessInfo.processInfo.arguments.contains("--hold-demo-uploads"),
                )
                let initialSync = CompanionSync(transport: transport, defaults: defaults, cachesToDisk: false)
                sync = initialSync
                // Only the interrupted-upload fixture keeps the demo ledger across demo launches.
                let keepsEntries = ProcessInfo.processInfo.arguments.contains("--preserve-demo-deliveries")
                if !keepsEntries {
                    CompanionChatOutbox.resetDemo()
                }
                commands = CompanionCommands(
                    sync: initialSync, deliveryStore: .demo(defaults: defaults, keepsEntries: keepsEntries),
                )
                return
            }
        #endif
        let transport = Self.laneTransport(CompanionSecureEnvironment.transport())
        let initialSync = CompanionSync(transport: transport)
        sync = initialSync
        commands = CompanionCommands(sync: initialSync)
        laneTransport = transport
    }

    /// iCloud with the direct lane beside it: what arrives there is applied at once.
    private static func laneTransport(_ base: CloudKitCompanionTransport) -> CompanionLaneTransport {
        CompanionLaneTransport(base: base, accepts: [.state, .alerts, .receipts]) { zones in
            Task { @MainActor in
                // A new question also needs its notifications reconciled, which only the full refresh does.
                await CompanionEnvironment.shared.sync.refresh(lane: zones.contains(.alerts) ? [] : zones)
            }
        }
    }

    func installConfirmedConnection(
        _ connection: CompanionSecureEnvironment.ConfirmedConnection, pairID: UUID,
    ) throws {
        let transport = Self.laneTransport(connection.transport)
        let nextSync = CompanionSync(transport: transport)
        let nextCommands = CompanionCommands(sync: nextSync)
        try CompanionSecureEnvironment.adopt(connection)
        sync = nextSync
        commands = nextCommands
        laneTransport = transport
        confirmedPairID = pairID
        hasActivePair = true
        connectionRevision = UUID()
    }

    /// Focus in or typing into any text field renews the lease as `composing` (at most once a minute);
    /// UIKit posts these for SwiftUI's fields too, so no view needs to know about the lease.
    func observeTyping() {
        guard typingObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let typing: [Notification.Name] = [
            UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification,
            UITextField.textDidChangeNotification, UITextView.textDidChangeNotification,
        ]
        let ended: [Notification.Name] = [
            UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification,
        ]
        typingObservers = typing.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let env = CompanionEnvironment.shared
                    let now = Date()
                    guard now.timeIntervalSince(env.lastComposingSignal) >= 20 else { return }
                    env.lastComposingSignal = now
                    let presence = env.sync.presence
                    Task { await presence.handle(.composing) }
                }
            }
        } + ended.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let env = CompanionEnvironment.shared
                    env.lastComposingSignal = .distantPast
                    env.sync.presence.endComposing()
                }
            }
        }
    }

    /// Leaving the front ends the lease at once, within the time iOS grants for it.
    func endPresence() {
        let presence = sync.presence
        let task = BackgroundTask()
        task.begin()
        Task {
            await lane.follow(nil, transport: laneTransport, inFront: false)
            await presence.handle(.background)
            task.end()
        }
    }

    /// The demo talks to a simulated Mac and never claims a missing pair.
    func refreshPairingStatus() async {
        guard !CompanionRouter.isDemo else { return }
        hasActivePair = await Task.detached { CompanionSecureEnvironment.hasActivePair() }.value
    }
}

extension CompanionEnvironment {
    func handle(
        action: String, questionID: String?, sessionID: UUID?, text: String?, page: String? = nil,
        askedAt: Date? = nil,
    ) async {
        // A tap may launch the app: questions and labels come from the cache, read off the main thread.
        await sync.waitForCache()
        if await handleOptionAction(
            action, questionID: questionID, sessionID: sessionID, page: page, askedAt: askedAt,
        ) {
            return
        }
        switch action {
        case CompanionNotificationCategories.replyAction:
            guard let questionID, let text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if await sendFromNotification(
                .answerQuestion, questionID: questionID, sessionID: sessionID, text: text, pageKey: page,
                askedAt: askedAt,
            ) {
                PushLog.recordAnswer(project: sync.questions[questionID]?.project)
            }
        case CompanionNotificationCategories.approveAction, CompanionNotificationCategories.declineAction:
            guard let questionID else { return }
            await sendFromNotification(
                action == CompanionNotificationCategories.approveAction ? .approveDelegation : .declineDelegation,
                questionID: questionID, sessionID: sessionID, askedAt: askedAt,
            )
        case CompanionNotificationCategories.boardFitsAction, CompanionNotificationCategories.boardBrokenAction:
            await sendBoardVerdictFromNotification(
                fits: action == CompanionNotificationCategories.boardFitsAction, questionID: questionID, text: text,
                askedAt: askedAt,
            )
        case CompanionNotificationCategories.writeAction:
            router.tab = .now
            router.composesInSession = true
            router.openedSessionID = sessionID
        default:
            // A tap lands on the question itself, not on the session's history.
            router.tab = .now
            if let questionID, sync.questions[questionID] != nil {
                router.openedSessionID = nil
                router.answeringQuestionID = questionID
            } else {
                router.openedSessionID = sessionID
            }
        }
    }

    /// An option pressed in a notification is bound to that page, never another terminal dialog.
    private func handleOptionAction(
        _ action: String, questionID: String?, sessionID: UUID?, page: String?, askedAt: Date?,
    ) async -> Bool {
        guard action.hasPrefix(CompanionNotificationCategories.chooseActionPrefix), let questionID else { return false }
        let number = action.dropFirst(CompanionNotificationCategories.chooseActionPrefix.count)
        await sendFromNotification(
            .chooseOption, questionID: questionID, sessionID: sessionID,
            text: String(number) + (page.map { CompanionQuestion.pageSeparator + $0 } ?? ""), askedAt: askedAt,
        )
        return true
    }

    /// "Passt" / "Noch kaputt" from the note: the issue comes from the question ID alone, the command
    /// ID from the occurrence and the words, so a redelivered action is the same command. "Noch kaputt"
    /// without words is not sent.
    private func sendBoardVerdictFromNotification(
        fits: Bool,
        questionID: String?,
        text: String?,
        askedAt: Date?,
    ) async {
        guard let questionID, let issue = CompanionQuestion.boardIssue(inQuestionID: questionID) else { return }
        let words = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard fits || !words.isEmpty else { return }
        let project = sync.questions[questionID]?.project
        let commandID = CompanionBoardVerdict.commandID(occurrence: questionID, issue: issue, fits: fits, text: words)
        // The same answer was already written (a redelivered action): nothing more to send or to report.
        guard !commands.deliveries.contains(where: { $0.id == commandID }) else { return }
        guard await commands.sendBoardVerdict(
            issue: issue, occurrence: questionID, project: project, askedAt: askedAt, fits: fits, text: words,
        ) != nil else {
            let label = CompanionCommand.Action.boardVerdict.deliveryLabel(target: project)
            await CompanionCommands.notifyUnsent(
                commandID,
                title: String(localized: "Nicht gesendet: \(label)"),
                reason: String(localized: "Ging nicht raus. Öffne die App, um es erneut zu senden."),
            )
            return
        }
    }

    /// Tracked like any command from the app; an upload that fails from the notification, where
    /// nothing else would show it, leaves a note of its own (one per command, gone after a retry).
    @discardableResult
    private func sendFromNotification(
        _ action: CompanionCommand.Action, questionID: String, sessionID: UUID?, text: String? = nil,
        pageKey: String? = nil, askedAt: Date? = nil,
    ) async -> Bool {
        let label = action.deliveryLabel(target: sync.questions[questionID]?.project)
        let commandID = UUID()
        guard await commands.send(
            action, questionID: questionID, sessionID: sessionID, text: text, commandID: commandID,
            pageKey: pageKey, label: label, questionAskedAt: askedAt,
        ) != nil else {
            await CompanionCommands.notifyUnsent(
                commandID, title: String(localized: "Nicht gesendet: \(label)"),
                reason: String(localized: "Ging nicht raus. Öffne die App, um es erneut zu senden."),
            )
            return false
        }
        return true
    }
}

/// One stretch of background time, ended once, by the work or by iOS.
@MainActor
private final class BackgroundTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    func begin() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "companion.presence") { [self] in end() }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
