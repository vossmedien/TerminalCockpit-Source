import CloudKitCompanionAdapter
import Foundation
import LeitstandFeature
import LeitstandRelayAdapter
import Observation

/// Owns the one outbound connection to the Leitstand relay and its session (ADR 0064). The primary
/// window's loop builds the rows and carries out the commands; nothing here reads app state.
@MainActor
@Observable
final class CockpitLeitstand {
    typealias Executor = @MainActor (LeitstandCommand) async -> LeitstandCommandResult

    static let shared = CockpitLeitstand()
    private static let notReady = LeitstandCommandResult.failed(
        "failed", String(localized: "Die App ist noch nicht bereit. Versuch es gleich noch einmal.", bundle: .main),
    )

    private(set) var state = LeitstandRelayConnection.State.stopped
    /// Open and greeted: rows and events reach the relay.
    private(set) var isOpen = false
    @ObservationIgnored private var connection: LeitstandRelayConnection?
    @ObservationIgnored private var session: LeitstandSession?
    @ObservationIgnored private var relay: URL?
    /// Counts connections: a stopped one may still call back and must not reach its successor.
    @ObservationIgnored private var generation = 0
    /// One ledger for the app's lifetime, whatever address the relay has.
    @ObservationIgnored private lazy var ledger = LeitstandCommandLedger(store: LeitstandLedgerFile(
        url: OpenCodeSessionSupport.applicationSupport.appending(path: "leitstand-commands.json"),
    ))
    /// The primary window's command path and its "publish now"; the loop sets both on every tick.
    @ObservationIgnored var executor: Executor?
    @ObservationIgnored var onDemand: (@MainActor () -> Void)?
    /// What the history events are compared against (`CockpitRootView+LeitstandHistory`).
    @ObservationIgnored var history = LeitstandHistoryMemory()

    var demandedAreas: Set<LeitstandArea> {
        session?.demandedAreas ?? []
    }

    /// Follows the settings: connects, moves to a changed address, or disconnects.
    func reconcile() async {
        let wanted = LeitstandSetting.isEnabled ? LeitstandSetting.relayURL : nil
        guard wanted != relay else { return }
        relay = wanted
        let previous = connection
        generation += 1
        connection = nil
        session = nil
        closed()
        await previous?.stop()
        // A second call may have run during the wait; the newest setting wins.
        guard relay == wanted, connection == nil else { return }
        guard let wanted else {
            state = .stopped
            return
        }
        await connect(to: wanted)
    }

    /// After a new key: a connection that gave up for lack of one tries again.
    func reconnect() async {
        await connection?.reconnectNow()
    }

    func publish(_ area: LeitstandArea, rows: [any LeitstandRow]) {
        session?.publish(area, rows: rows)
    }

    func send(_ kpi: LeitstandKPI) {
        session?.sendKPI(kpi)
    }

    func send(_ event: LeitstandEvent) {
        session?.sendEvent(event)
    }

    /// A limit switch has no state to compare afterwards, so the switch reports itself.
    func noteLimitSwitch(_ session: WorkspaceSession) {
        send(LeitstandEvent(
            at: Date(), kind: .limitSwitch, project: session.project,
            sessionID: session.id.rawValue.uuidString.lowercased(),
        ))
    }

    private func connect(to url: URL) async {
        let mine = generation
        let connection = LeitstandRelayConnection(
            url: url, token: { await LeitstandSetting.token() },
            onOpen: { [weak self] in self?.current(mine)?.opened() },
            onClose: { [weak self] in self?.current(mine)?.closed() },
            onText: { [weak self] in self?.current(mine)?.receive($0) },
            onState: { [weak self] in self?.current(mine)?.state = $0 },
        )
        session = LeitstandSession(
            transport: connection, macName: CompanionMacName.value,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
            ledger: ledger,
            handler: { [weak self] command in await self?.executor?(command) ?? Self.notReady },
        )
        session?.onCompanionFrame = { CockpitCompanion.shared.laneTransport?.receive($0) }
        session?.onPhonesListening = { [weak self] _ in self?.current(mine)?.attachCompanionLane() }
        self.connection = connection
        await connection.start()
    }

    /// The iPhone's direct lane rides this connection (ADR 0064, point 8): sealed records leave through it
    /// only while the relay reports a listening phone. Framing runs where the records are saved, off this actor.
    func attachCompanionLane() {
        let lane = CockpitCompanion.shared.laneTransport
        guard isOpen, session?.phonesListening == true else {
            lane?.attach(nil)
            return
        }
        let mine = generation
        lane?.attach { frame in
            guard let text = LeitstandWire.text(LeitstandCompanionFrame(data: frame)) else { return }
            Task { @MainActor in CockpitLeitstand.shared.current(mine)?.session?.sendCompanion(encoded: text) }
        }
    }

    private func opened() {
        session?.transportDidOpen()
        isOpen = true
    }

    private func current(_ generation: Int) -> CockpitLeitstand? {
        generation == self.generation ? self : nil
    }

    /// Nothing is compared while the relay is out of reach: the first reading afterwards is a new start,
    /// so what opened and closed in between leaves no history event instead of a burst with wrong times.
    private func closed() {
        isOpen = false
        attachCompanionLane()
        session?.transportDidClose()
        history.questions = nil
        history.workers = nil
    }

    /// A newly watched area or explicit resync is built at once instead of waiting for the next tick.
    private func receive(_ text: String) {
        guard let session else { return }
        let before = session.demandedAreas
        let isResync = if case .resync = LeitstandInbound.parse(text) {
            true
        } else {
            false
        }
        session.receive(text)
        if isResync || !session.demandedAreas.isSubset(of: before) {
            onDemand?()
        }
    }
}
