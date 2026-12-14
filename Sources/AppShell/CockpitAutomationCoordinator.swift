import AppleMailAdapter
import AutomationDomain
import InboxFeature
import MailboxFeature
import Observation
import PersistenceAPI
import SchedulingFeature

/// One composition object per application environment; all windows share its scheduler owner.
@MainActor
@Observable
public final class CockpitAutomationCoordinator {
    public let inbox: InboxController
    public let scheduling: SchedulingController
    public let mailSources: MailboxSourceRegistry
    public let executor: CockpitScheduledActionExecutor
    let inboxProjection: CockpitInboxProjection
    let scheduleAuthorization: CockpitScheduleAuthorization
    let nativeInstructions: any NativeInstructionPersistence
    let scheduleControl: CockpitScheduleControlAdapter
    @ObservationIgnored private var mailDelegation: (@MainActor (MailWorkRequest) async throws -> Void)?

    public init(
        persistence: any InboxPersistence & SchedulingPersistence & NativeInstructionPersistence,
        mailReaders: [any MailboxReading]? = nil,
    ) {
        let sources = MailboxSourceRegistry(readers: mailReaders ?? [AppleMailReader()])
        let executor = CockpitScheduledActionExecutor()
        nativeInstructions = persistence
        mailSources = sources
        self.executor = executor
        inboxProjection = CockpitInboxProjection(persistence: persistence)
        inbox = InboxController(persistence: persistence)
        let scheduler = SchedulingController(
            persistence: persistence, executor: executor, inbox: persistence,
            mailResolver: CockpitScheduledMailResolver(sources: sources),
        )
        scheduling = scheduler
        let control = CockpitScheduleControlAdapter(persistence: persistence, controller: scheduler)
        scheduleControl = control
        scheduler.controlCycle = { await control.cycle() }
        scheduleAuthorization = CockpitScheduleAuthorization(
            persistence: persistence, nativeInstructions: persistence, scheduling: scheduler,
        )
        inbox.dispositionDidChange = { [inboxProjection] in inboxProjection.dispositionChanged($0) }
        scheduler.inboxDidChange = { [inboxProjection] in inboxProjection.invalidate() }
    }

    public func start() {
        guard !CockpitGlobalStopPolicy.shared.isStopped else { return }
        scheduling.start()
    }

    public func stop() {
        scheduling.stop()
    }

    public func configureMailDelegation(_ handler: @escaping @MainActor (MailWorkRequest) async throws -> Void) {
        mailDelegation = handler
    }

    public func delegateMail(_ request: MailWorkRequest) async throws {
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try request.validate()
        guard let mailDelegation else {
            throw AutomationStoreError.invalidInput("Die Projektdelegation ist noch nicht verbunden.")
        }
        try await mailDelegation(request)
    }
}
