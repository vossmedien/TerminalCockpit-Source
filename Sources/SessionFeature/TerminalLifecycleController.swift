import AppKit
import Foundation
import Observation
import TerminalAPI

@MainActor
@Observable
public final class TerminalLifecycleController: TerminalSessionDelegate {
    let session: any TerminalSession
    private var lastConfiguration: TerminalLaunchConfiguration?
    private var lastRequestedSurfaceSize: CGSize?

    public private(set) var state = TerminalLifecycleState.idle
    public private(set) var title = ""
    public private(set) var workingDirectory: String?
    public private(set) var outputSequence = 0
    public private(set) var columns: Int?
    public private(set) var rows: Int?

    public init(session: any TerminalSession) {
        self.session = session
        session.delegate = self
    }

    public var surface: NSView {
        session.surface
    }

    public var isRunning: Bool {
        session.isRunning
    }

    public var isSurfaceActive: Bool {
        session.isSurfaceActive
    }

    /// Set while the process runs in the persistent host and outlives the app.
    public var persistenceKey: String? {
        session.persistenceKey
    }

    /// The last start reattached to a process that kept running; its turn was never cut off.
    public var didReattach: Bool {
        session.didReattach
    }

    public var snapshotText: String {
        session.snapshotText()
    }

    public var currentViewportText: String {
        session.currentViewportText()
    }

    /// The program's current screen, independent of where the user scrolled the tile.
    public var liveScreenText: String {
        session.liveScreenText()
    }

    /// The program's current screen without dim text (hints, Claude's prompt suggestion).
    public var liveTypedScreenText: String {
        session.liveTypedScreenText()
    }

    /// See `TerminalSession.showsLiveScreen`.
    public var showsLiveScreen: Bool {
        session.showsLiveScreen
    }

    public var lastUserKeystroke: Date? {
        session.lastUserKeystroke()
    }

    public func start(configuration: TerminalLaunchConfiguration) throws {
        guard !isBusy else { throw TerminalLifecycleError.busy }
        resetPresentation()
        state = .starting
        do {
            try session.start(configuration: configuration)
            lastConfiguration = configuration
            if case .starting = state, let processIdentifier = session.processIdentifier {
                state = .running(processIdentifier: processIdentifier)
            }
        } catch {
            fail(error)
            throw error
        }
    }

    public func start(preparedConfiguration: PreparedTerminalLaunchConfiguration) throws {
        guard !isBusy else { throw TerminalLifecycleError.busy }
        resetPresentation()
        state = .starting
        do {
            try session.start(preparedConfiguration: preparedConfiguration)
            lastConfiguration = preparedConfiguration.configuration
            if case .starting = state, let processIdentifier = session.processIdentifier {
                state = .running(processIdentifier: processIdentifier)
            }
        } catch {
            fail(error)
            throw error
        }
    }

    public func send(_ data: Data) throws {
        guard state.isInteractive else { throw TerminalError.notRunning }
        if let reason = workInputRestriction?(), data != Data([0x03]), data != Data([0x1B]) {
            throw TerminalError.workRestricted(reason)
        }
        try session.send(data)
    }

    public func sendCursorDown() throws {
        guard state.isInteractive else { throw TerminalError.notRunning }
        try session.sendCursorDown()
    }

    public func setFileDropHandler(_ handler: (@MainActor ([URL], [Data]) -> Bool)?) {
        session.fileDropHandler = handler
    }

    public func setSubmitInterceptor(_ interceptor: (@MainActor (String) -> Bool)?) {
        session.submitInterceptor = interceptor
    }

    public var userInputProvenance: TerminalUserInputProvenance? {
        session.userInputProvenance
    }

    public var workInputRestriction: (@MainActor () -> String?)? {
        get { session.workInputRestriction }
        set { session.workInputRestriction = newValue }
    }

    public func setInputEditGate(_ gate: (@MainActor (TerminalCaretSnapshot) -> TerminalInputEditContext?)?) {
        session.inputEditGate = gate
    }

    public func performInputEdit(_ command: TerminalEditCommand) -> Bool {
        guard allowsInputEdits else { return false }
        return session.performInputEdit(command)
    }

    public func sendPastedText(_ text: String) throws {
        guard state.isInteractive else { throw TerminalError.notRunning }
        if let reason = workInputRestriction?() {
            guard let draftPasting = session as? any TerminalDraftPasting,
                  try draftPasting.pasteDraftUnderWorkRestriction(text)
            else { throw TerminalError.workRestricted(reason) }
            return
        }
        try session.sendPastedText(text)
    }

    public func interrupt() throws {
        guard state.isInteractive else { throw TerminalError.notRunning }
        try session.interrupt()
    }

    public func resize(to size: CGSize) {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0
        else { return }
        if let lastRequestedSurfaceSize,
           abs(lastRequestedSurfaceSize.width - size.width) < 0.5,
           abs(lastRequestedSurfaceSize.height - size.height) < 0.5 {
            return
        }
        lastRequestedSurfaceSize = size
        session.resizeSurface(to: size)
    }

    public func setSurfaceActive(_ active: Bool) {
        session.setSurfaceActive(active)
    }

    public func setFontSize(_ size: CGFloat) {
        session.setFontSize(size)
    }

    public func focus() {
        session.focus()
    }

    public func stop(
        gracePeriod: Duration = .seconds(2),
        forcePeriod: Duration = .seconds(2),
    ) async throws {
        guard session.isRunning else { return }
        state = .stopping(processIdentifier: session.processIdentifier)
        session.terminate()
        if await waitUntilStopped(for: gracePeriod) {
            return
        }
        session.forceTerminate()
        guard await waitUntilStopped(for: forcePeriod) else {
            let error = TerminalLifecycleError.stopTimedOut
            fail(error)
            throw error
        }
    }

    public func restart() async throws {
        guard let lastConfiguration else { throw TerminalLifecycleError.missingRestartConfiguration }
        if session.isRunning {
            try await stop()
        }
        try start(configuration: lastConfiguration)
    }

    public func restartStopped() throws {
        guard !session.isRunning else { throw TerminalLifecycleError.busy }
        guard let lastConfiguration else { throw TerminalLifecycleError.missingRestartConfiguration }
        try start(configuration: lastConfiguration)
    }

    public var canRestart: Bool {
        lastConfiguration != nil
    }

    public var launchExecutable: URL? {
        isRunning ? lastConfiguration?.executable : nil
    }

    public func terminalSession(_: any TerminalSession, didReceive event: TerminalEvent) {
        switch event {
        case let .started(processIdentifier):
            state = .running(processIdentifier: processIdentifier)
        case let .outputChanged(sequence):
            outputSequence = sequence
        case let .resized(columns, rows):
            self.columns = columns
            self.rows = rows
        case let .titleChanged(title):
            self.title = title
        case let .workingDirectoryChanged(directory):
            workingDirectory = directory
        case let .terminated(exitCode):
            guard !session.isRunning else { return }
            let requested = if case .stopping = state {
                true
            } else {
                false
            }
            state = .exited(code: exitCode, requested: requested)
        }
    }
}

private extension TerminalLifecycleController {
    var isBusy: Bool {
        switch state {
        case .starting: true
        case .running, .stopping: session.isRunning
        case .idle, .exited, .failed: false
        }
    }

    func waitUntilStopped(for duration: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: duration)
        while session.isRunning, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard !session.isRunning else { return false }
        if case .stopping = state {
            state = .exited(code: nil, requested: true)
        }
        return true
    }

    func resetPresentation() {
        title = ""
        workingDirectory = nil
        outputSequence = 0
        columns = nil
        rows = nil
        lastRequestedSurfaceSize = nil
    }

    func fail(_ error: Error) {
        state = .failed(TerminalLifecycleFailure(message: error.localizedDescription))
    }
}

public extension TerminalLifecycleController {
    var retainedProcess: RetainedTerminalProcess? {
        isRunning ? lastConfiguration?.persistence?.retainedProcess : nil
    }
}
