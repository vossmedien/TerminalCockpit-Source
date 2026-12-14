import AppKit
import Darwin
import Foundation
import OSLog
@preconcurrency import SwiftTerm
import TerminalAPI

/// SwiftTerm-backed implementation of the engine-neutral terminal contract.
@MainActor
public final class SwiftTermSession: NSObject, TerminalSession {
    private static let logger = Logger(
        subsystem: "de.exampleorg.TerminalCockpit",
        category: "TerminalProcess",
    )
    /// Internal for the screen reads in `CockpitTerminalView+ScreenText.swift` and the hosted launch.
    let terminalView: CockpitTerminalView
    /// The persistent host for launches that ask to outlive the app; nil runs every process locally.
    let host: TerminalHostClient?
    /// The host session this terminal shows, while it runs there. For a session on another Mac the
    /// identifier is the local stand-in's and `remote` names that Mac's host and process (ADR 0063).
    var hostedSession: (key: String, processIdentifier: Int32, reattached: Bool, remote: HostedRemoteProcess?)?
    /// The attach of a remote tile until its stand-in runs; nil otherwise (ADR 0063).
    var remoteAttach: TerminalRemoteAttach?
    /// Why the last attach ended without a process, for a `finishStart` that asks afterwards.
    var remoteStartFailure: (any Error)?
    /// The admission of this start saw the key's process in the other Mac's host.
    var remoteReattachExpected = false
    var requiresResourceStartControl = false
    var resourceStartAuthorization: TerminalResourceStartAuthorization?
    /// Captured only in the successful start/reattach path; observation never creates a binding.
    var resourceProcessIdentity: TerminalProcessIdentity?
    /// The identifier reported at start. SwiftTerm marks the process stopped at PTY end of file,
    /// before its exit handler runs, so `processIdentifier` is already nil when the exit arrives.
    var startedProcessIdentifier: Int32?
    private var outputNotificationTask: Task<Void, Never>?
    private var pendingOutputSequence = 0

    public weak var delegate: (any TerminalSessionDelegate)?

    public var surface: NSView {
        terminalView
    }

    public var isRunning: Bool {
        remoteAttach != nil || terminalView.isProcessRunning
    }

    public var processIdentifier: Int32? {
        guard isRunning, remoteAttach == nil else { return nil }
        if let hostedSession {
            return hostedSession.processIdentifier
        }
        let processIdentifier = terminalView.process.shellPid
        return processIdentifier > 0 ? processIdentifier : nil
    }

    public var isSurfaceActive: Bool {
        terminalView.isRendererActive
    }

    public init(
        rendererInitiallyActive: Bool = true, host: TerminalHostClient? = nil,
        engine: TerminalEngineOptions = TerminalEngineOptions(),
    ) {
        terminalView = CockpitTerminalView(frame: .zero)
        terminalView.engine = engine
        self.host = host
        super.init()
        configureTerminal()
        terminalView.setRendererActive(rendererInitiallyActive)
        terminalView.outputActivityHandler = { [weak self] sequence in
            self?.scheduleOutputNotification(sequence: sequence)
        }
    }

    public func start(configuration: TerminalLaunchConfiguration) throws {
        guard !isRunning else { throw TerminalError.alreadyRunning }
        try configuration.validate()
        try startValidated(configuration)
    }

    public func start(preparedConfiguration: PreparedTerminalLaunchConfiguration) throws {
        guard !isRunning else { throw TerminalError.alreadyRunning }
        try startValidated(preparedConfiguration.configuration)
    }

    private func startValidated(_ configuration: TerminalLaunchConfiguration) throws {
        guard !requiresResourceStartControl || resourceStartAuthorization != nil else {
            throw HostClientError.rejected("resource admission is required")
        }
        defer {
            resourceStartAuthorization = nil
            remoteReattachExpected = false
        }
        resourceProcessIdentity = nil
        outputNotificationTask?.cancel()
        outputNotificationTask = nil
        pendingOutputSequence = 0
        terminalView.resetSession(scrollbackLines: configuration.scrollbackLines)
        hostedSession = nil
        startedProcessIdentifier = nil
        if try startHosted(configuration) {
            bindStartedProcessIdentity()
            startedProcessIdentifier = processIdentifier
            return
        }
        if requiresResourceStartControl, resourceStartAuthorization?.kind != .local {
            throw HostClientError.rejected("unadmitted local fallback")
        }
        try resourceStartAuthorization?.localCallbacks?.begin()
        TerminalDescriptorInheritance.markAllCloseOnExec()
        terminalView.startProcess(
            executable: configuration.executable.path,
            args: configuration.arguments,
            environment: Self.processEnvironment(for: configuration),
            execName: configuration.executable.lastPathComponent,
            currentDirectory: configuration.workingDirectory.path,
        )
        try resourceStartAuthorization?.localCallbacks?.finish()

        if let processIdentifier {
            bindStartedProcessIdentity()
            startedProcessIdentifier = processIdentifier
            delegate?.terminalSession(self, didReceive: .started(processIdentifier: processIdentifier))
        }
    }

    public func send(_ data: Data) throws {
        guard isRunning else { throw TerminalError.notRunning }
        let bytes = Array(data)
        terminalView.writeToProcess(bytes[...])
    }

    public var fileDropHandler: (@MainActor ([URL], [Data]) -> Bool)? {
        get { terminalView.fileDropHandler }
        set { terminalView.fileDropHandler = newValue }
    }

    public var submitInterceptor: (@MainActor (String) -> Bool)? {
        get { terminalView.submitInterceptor }
        set {
            terminalView.submitInterceptor = newValue
            CockpitTerminalView.installSubmitMonitor()
        }
    }

    public var workInputRestriction: (@MainActor () -> String?)? {
        get { terminalView.workInputRestriction }
        set {
            terminalView.workInputRestriction = newValue
            CockpitTerminalView.installSubmitMonitor()
        }
    }

    public var inputEditGate: (@MainActor (TerminalCaretSnapshot) -> TerminalInputEditContext?)? {
        get { terminalView.inputEditGate }
        set {
            terminalView.inputEditGate = newValue
            CockpitTerminalView.installSubmitMonitor()
        }
    }

    public func performInputEdit(_ command: TerminalEditCommand) -> Bool {
        terminalView.performInputEdit(command)
    }

    public var userInputProvenance: TerminalUserInputProvenance? {
        terminalView.userInputProvenance
    }

    public func resizeSurface(to size: CGSize) {
        // SwiftUI updates descriptors without changing geometry. SwiftTerm's setter schedules
        // a complete Metal redraw even for the same size; AppKit already applied real changes.
        guard terminalView.frame.size != size else { return }
        terminalView.prepareRendererForResize()
        terminalView.setFrameSize(size)
    }

    public func focus() {
        terminalView.focusForUserInteraction()
    }

    public func interrupt() throws {
        guard isRunning else { throw TerminalError.notRunning }
        try send(Data([0x03]))
    }

    public func terminate() {
        sendSignal(SIGTERM)
    }

    public func forceTerminate() {
        sendSignal(SIGKILL)
    }

    private func configureTerminal() {
        terminalView.processDelegate = self
        terminalView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        terminalView.nativeForegroundColor = .textColor
        terminalView.nativeBackgroundColor = .textBackgroundColor
        terminalView.caretColor = .controlAccentColor
        terminalView.allowMouseReporting = true
        // Option types the layout's characters ("@", "[", "|", "€" on a German keyboard) as in
        // every Mac text field; as Meta it would send Escape sequences instead.
        terminalView.optionAsMetaKey = false
        terminalView.translatesAutoresizingMaskIntoConstraints = false
    }

    private func scheduleOutputNotification(sequence: Int) {
        pendingOutputSequence = sequence
        guard outputNotificationTask == nil else { return }
        // Hidden terminals keep their screen and question state; publish changes less often.
        let delay: Duration = terminalView.isRendererActive ? .milliseconds(100) : .seconds(1)
        outputNotificationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            defer { outputNotificationTask = nil }
            guard !Task.isCancelled else { return }
            delegate?.terminalSession(
                self,
                didReceive: .outputChanged(sequence: pendingOutputSequence),
            )
        }
    }

    private func flushOutputNotification() {
        guard outputNotificationTask != nil else { return }
        outputNotificationTask?.cancel()
        outputNotificationTask = nil
        delegate?.terminalSession(
            self,
            didReceive: .outputChanged(sequence: pendingOutputSequence),
        )
    }

    private func sendSignal(_ signal: Int32) {
        if let remoteAttach {
            return remoteAttach.stop(signal)
        }
        if signalHostedSession(signal) {
            return
        }
        guard let processIdentifier else { return }
        if kill(-processIdentifier, signal) != 0 {
            kill(processIdentifier, signal)
        }
    }
}

extension SwiftTermSession: @preconcurrency LocalProcessTerminalViewDelegate {
    public func sizeChanged(source _: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        delegate?.terminalSession(self, didReceive: .resized(columns: newCols, rows: newRows))
    }

    public func setTerminalTitle(source _: LocalProcessTerminalView, title: String) {
        delegate?.terminalSession(self, didReceive: .titleChanged(title))
    }

    public func hostCurrentDirectoryUpdate(source _: TerminalView, directory: String?) {
        delegate?.terminalSession(self, didReceive: .workingDirectoryChanged(directory))
    }

    public func processTerminated(source _: TerminalView, exitCode: Int32?) {
        flushOutputNotification()
        let status = ProcessExitStatus.recover(waitStatus: exitCode, processIdentifier: startedProcessIdentifier)
        startedProcessIdentifier = nil
        let normalizedExitCode = ProcessExitStatus.normalize(waitStatus: status)
        Self.logger
            .notice("Terminal process ended with status \(String(describing: normalizedExitCode), privacy: .public)")
        delegate?.terminalSession(
            self,
            didReceive: .terminated(exitCode: normalizedExitCode),
        )
    }
}

public extension SwiftTermSession {
    /// Only a drawn tile's screen follows the program; out of view the text is a fixed-size mirror.
    var showsLiveScreen: Bool {
        terminalView.isRendererActive && !terminalView.isRendererReplayInProgress
    }
}
