import Foundation

/// Outbound text channel; the adapter feeds inbound text to `LeitstandSession.receive`.
public protocol LeitstandTransport: Sendable {
    func send(_ text: String) async throws
}

public typealias LeitstandCommandHandler = @MainActor (LeitstandCommand) async -> LeitstandCommandResult

@MainActor
public final class LeitstandSession {
    private struct Outgoing {
        var text: String
        var area: LeitstandArea?
    }

    public private(set) var demandedAreas: Set<LeitstandArea> = []
    /// The iPhone's direct lane (ADR 0064, point 8): whether a phone listens, and what one sent.
    public private(set) var phonesListening = false
    public var onPhonesListening: (@MainActor (Bool) -> Void)?
    public var onCompanionFrame: (@MainActor (String) -> Void)?
    private let transport: any LeitstandTransport
    private let macName: String
    private let appVersion: String
    private let handler: LeitstandCommandHandler
    private let ledger: LeitstandCommandLedger
    private var feeds: [LeitstandArea: LeitstandAreaFeed]
    private var isOpen = false
    private var generation = 0
    private var outbox: [Outgoing] = []
    private var pump: Task<Void, Never>?
    private var commandTasks: [UUID: Task<Void, Never>] = [:]

    public init(
        transport: any LeitstandTransport, macName: String, appVersion: String,
        ledger: LeitstandCommandLedger, handler: @escaping LeitstandCommandHandler,
        makeEpoch: @escaping @Sendable () -> String = { UUID().uuidString },
    ) {
        self.transport = transport
        self.macName = macName
        self.appVersion = appVersion
        self.ledger = ledger
        self.handler = handler
        feeds = Dictionary(uniqueKeysWithValues: LeitstandArea.allCases.map {
            ($0, LeitstandAreaFeed(area: $0, makeEpoch: makeEpoch))
        })
    }

    public func transportDidOpen() {
        generation += 1
        outbox.removeAll()
        isOpen = true
        resetAllFeeds()
        demandedAreas = []
        setPhonesListening(false)
        enqueue(LeitstandHello(name: macName, build: appVersion), area: nil)
    }

    public func transportDidClose() {
        generation += 1
        isOpen = false
        outbox.removeAll()
        resetAllFeeds()
        demandedAreas = []
        setPhonesListening(false)
    }

    public func receive(_ text: String) {
        switch LeitstandInbound.parse(text) {
        case let .demand(areas):
            for area in areas.subtracting(demandedAreas) {
                feeds[area]?.reset()
            }
            demandedAreas = areas
        case let .resync(area):
            feeds[area]?.reset()
        case let .command(incoming):
            handle(incoming)
        case let .companion(frame):
            onCompanionFrame?(frame)
        case let .lane(phones):
            setPhonesListening(phones > 0)
        case nil:
            break
        }
    }

    public func publish(_ area: LeitstandArea, rows: [any LeitstandRow]) {
        guard isOpen, demandedAreas.contains(area), let message = feeds[area]?.publish(rows) else { return }
        enqueue(message, area: area)
    }

    public func sendKPI(_ kpi: LeitstandKPI) {
        enqueue(kpi, area: nil)
    }

    public func sendEvent(_ event: LeitstandEvent) {
        enqueue(event, area: nil)
    }

    /// An encoded `LeitstandCompanionFrame`; dropped while no phone listens, iCloud carries the records anyway.
    public func sendCompanion(encoded text: String) {
        guard phonesListening else { return }
        enqueue(text: text, area: nil)
    }

    private func setPhonesListening(_ listening: Bool) {
        guard listening != phonesListening else { return }
        phonesListening = listening
        onPhonesListening?(listening)
    }

    /// Waits until queued sends and running commands are done (used by tests and shutdown).
    public func waitUntilIdle() async {
        while pump != nil || !commandTasks.isEmpty {
            if let pump {
                await pump.value
            }
            for task in commandTasks.values {
                await task.value
            }
            await Task.yield()
        }
    }

    private func resetAllFeeds() {
        for area in LeitstandArea.allCases {
            feeds[area]?.reset()
        }
    }

    private func handle(_ incoming: LeitstandIncomingCommand) {
        switch incoming {
        case let .rejected(id, reason):
            sendResult(id, .rejected(reason, "Der Befehl ist ungültig."))
        case let .command(command):
            switch ledger.begin(id: command.id) {
            case .ignore: break
            case let .resend(result): sendResult(command.id, result)
            case .run: run(command)
            }
        }
    }

    private func run(_ command: LeitstandCommand) {
        let key = UUID()
        commandTasks[key] = Task { [weak self] in
            guard let self else { return }
            let result = await handler(command)
            ledger.finish(id: command.id, result: result)
            sendResult(command.id, result)
            commandTasks[key] = nil
        }
    }

    private func sendResult(_ id: String, _ result: LeitstandCommandResult) {
        enqueue(LeitstandResultMessage(id: id, result: result), area: nil)
    }

    private func enqueue(_ value: some Encodable, area: LeitstandArea?) {
        guard isOpen, let text = LeitstandWire.text(value) else { return }
        enqueue(text: text, area: area)
    }

    private func enqueue(text: String, area: LeitstandArea?) {
        guard isOpen else { return }
        outbox.append(Outgoing(text: text, area: area))
        guard pump == nil else { return }
        pump = Task { [weak self] in await self?.drain() }
    }

    /// One serial pump keeps deltas in order.
    private func drain() async {
        while isOpen, !outbox.isEmpty {
            let next = outbox.removeFirst()
            let started = generation
            do {
                try await transport.send(next.text)
            } catch {
                if started == generation, let area = next.area {
                    sendFailed(area)
                }
            }
        }
        pump = nil
    }

    /// A lost snapshot or delta must not leave the relay with a gap: next publish is a snapshot.
    private func sendFailed(_ area: LeitstandArea) {
        feeds[area]?.reset()
        outbox.removeAll { $0.area == area }
    }
}
