import AppKit
import OSLog
@preconcurrency import SwiftTerm
import TerminalAPI

@MainActor
final class CockpitTerminalView: LocalProcessTerminalView {
    static let replayChunkSize = 16 * 1024
    static let logger = Logger(
        subsystem: "de.exampleorg.TerminalCockpit",
        category: "TerminalRenderer",
    )
    var didAttemptMetal = false
    var metalFramePacer: TerminalMetalFramePacer?
    private var diagnosticMarker: Data?
    private var diagnosticTail = Data()
    // A retained host sends its 64 KiB startup preamble plus its 2 MiB ring.
    // Keep the entire frame so a hidden renderer does not lose bytes between them.
    static let hostReplayCapacity = (2 * 1024 * 1024) + (64 * 1024)
    var outputTrace = TerminalReplayTrace(capacity: CockpitTerminalView.hostReplayCapacity)
    var rendererReplayTask: Task<Void, Never>?
    var rendererReplayGeneration = 0 {
        didSet { noteDiagnosticKeyboardState(source: .checkpoint) }
    }

    var rendererReplayCatchUp = BoundedTerminalTrace(capacity: CockpitTerminalView.hostReplayCapacity)
    var rendererPendingOutput = BoundedTerminalTrace(capacity: CockpitTerminalView.hostReplayCapacity)
    var rendererNeedsFullReplay = false
    /// Protocol-v2 attachment of a hosted session; nil while `process` carries the terminal.
    var hostStream: HostStream? {
        didSet { connectOutputScheduler(hostStream) }
    }

    /// Non-nil while a remote tile attaches: input waits here for its stand-in.
    var heldInput: [TerminalHeldInput]?
    /// Output this tile's background parser has not consumed yet (see the output scheduler).
    let parseBacklog = TerminalParseBacklog()
    var hostStreamSize: (columns: Int, rows: Int)?
    /// Set by `SwiftTermSession` before the first output; read when the headless emulator starts.
    var engine = TerminalEngineOptions()
    var scrollbackLines = 2000
    /// Counts starts; a queued headless reply of an earlier launch never reaches the next one.
    var launchGeneration = 0
    /// Size last given to the headless emulator, tracked here so a queue-fed one is never waited on.
    var headlessSize: (columns: Int, rows: Int)?
    /// Single-emulator mode: output a live renderer parsed and the headless one has not yet.
    var headlessPendingOutput = BoundedTerminalTrace(capacity: CockpitTerminalView.headlessPendingCapacity)
    var headlessNeedsFullReplay = false
    /// Renderer pool and warm set (TC#83); tests give a tile its own parking.
    var rendererParking = TerminalRendererParking.shared
    var rendererPark = TerminalRendererParkState()
    var rendererReplayOverlay: NSView?
    /// `OSC 7501` program status for the signal port (TC#80); nil until a handler is set.
    var programStatusTap: TerminalOsc7501Tap?
    weak static var diagnosticKeyboardView: CockpitTerminalView?
    /// Ephemeral view identity only: not a session, account, thread, path or keyboard value.
    let keyboardRecipientID = UUID()
    var diagnosticKeyboardProbe: TerminalKeyboardFocusProbe?
    /// Whether a reply is suppressed is decided when its bytes are fed: then the renderer either
    /// parses the same bytes and answers itself, or does not.
    lazy var headless = TerminalLiveSnapshot(
        parsesInBackground: engine.parsesInBackground,
    ) { [weak self] bytes, suppressed, generation in
        guard let self, generation == launchGeneration else { return }
        noteDiagnosticPacket(bytes, source: .headless, suppressed: suppressed)
        guard !suppressed else { return }
        writeToProcess(bytes)
    }

    private(set) var didSeeDiagnosticMarker = false
    private(set) var diagnosticOutputSequence = 0
    private(set) var isRendererActive = true {
        didSet {
            catchUpHeadlessIfBehind()
            noteDiagnosticKeyboardState(source: .checkpoint)
        }
    }

    var isRendererReplayInProgress = false {
        didSet {
            catchUpHeadlessIfBehind()
            noteDiagnosticKeyboardState(source: .checkpoint)
        }
    }

    /// Set only while recorded output is fed back into the view (synchronously, on the main thread).
    var isFeedingReplay = false {
        didSet {
            if diagnosticKeyboardProbe != nil, oldValue, !isFeedingReplay, isRendererReplayInProgress,
               terminal.keyboardEnhancementFlags != withStateTerminal(\.keyboardEnhancementFlags) {
                noteDiagnosticKeyboardState(source: .checkpoint)
            }
        }
    }

    /// Answers SwiftTerm generated to old terminal queries during a replay and did not send.
    private(set) var suppressedReplayResponses = 0
    var outputActivityHandler: ((Int) -> Void)?
    /// Asked when the user presses Return here; true consumes the key (see the submit monitor).
    /// Called on a plain Return with what was typed since the last one; true keeps the Return.
    var submitInterceptor: (@MainActor (String) -> Bool)?
    var submitRestriction: (@MainActor (String) -> String?)?
    /// Holds work submission, while manual draft typing and editing remain available.
    var workInputRestriction: (@MainActor () -> String?)?
    var draftPasteFeedbackHandler: (@MainActor (String?) -> Void)?
    /// Locates the CLI's input box for the Mac editing keys (see the editing-keys extension).
    var inputEditGate: (@MainActor (TerminalCaretSnapshot) -> TerminalInputEditContext?)?
    /// Looks once more after "clear input" whether text is left; any key typed meanwhile cancels it.
    var inputClearCheck: Task<Void, Never>?
    /// Keys typed since the last Return. The screen can lag behind fast typing, so a mention is
    /// also recognised from here.
    var typedSinceSubmit = ""
    var userInputProvenance = TerminalUserInputProvenance()
    /// When the user last pressed a key here; automatic input waits while they type.
    var lastUserKeyAt: Date?
    /// Monotone for this view's lifetime, including held/intercepted manual input attempts.
    var manualInputGeneration: UInt64? = 0
    /// A selection the CLI made from the mouse, followed from the reports sent and its copy.
    var mouseSelection = TerminalMouseSelection()
    /// Receives files and image data dropped onto the terminal; returns whether it took them.
    var fileDropHandler: (@MainActor ([URL], [Data]) -> Bool)? {
        didSet {
            if fileDropHandler == nil {
                unregisterDraggedTypes()
            } else {
                registerForDraggedTypes([.fileURL, .png, .tiff])
            }
        }
    }

    /// Replaying recorded output re-runs the program's old queries (cursor position, device
    /// attributes, focus reporting on). Their answers start with Escape and reached the program as
    /// input; an open Claude selection read that as Escape and declined the question (28.09.).
    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !isFeedingReplay else {
            noteDiagnosticPacket(data, source: .renderer, suppressed: true)
            suppressedReplayResponses += 1
            return
        }
        // Historical mouse and focus modes can persist between replay chunks. Suppress only
        // their reports until catchup finishes; ordinary input and live headless replies remain.
        if isRendererReplayInProgress, Self.isMouseReport(data) || Self.isFocusReport(data) {
            noteDiagnosticPacket(data, source: .renderer, suppressed: true)
            return
        }
        // A report belongs to the tile the user is working in. From a background tile the same
        // bytes reach a session that never asked for them: the leading Escape aborts its running
        // turn and the rest lands in its input line (wheel over a tile, 29.10.2026).
        if Self.isMouseReport(data) || Self.isFocusReport(data), !acceptsTerminalReports {
            noteDiagnosticPacket(data, source: .renderer, suppressed: true)
            return
        }
        noteDiagnosticPacket(data, source: .renderer, suppressed: false)
        mouseSelection.noteSent(data)
        if let hostStream {
            hostStream.noteUserInput(focused: isOutputFocused)
            hostStream.send(data)
        } else if !holds(.bytes(Array(data))) {
            super.send(source: source, data: data)
        }
    }

    /// The live program keeps its bell; replayed bytes do not ring it a second time.
    override func bell(source: Terminal) {
        guard TerminalBellPolicy.rings(
            isFeedingReplay: isFeedingReplay,
            isRendererReplayInProgress: isRendererReplayInProgress,
        ) else { return }
        super.bell(source: source)
    }

    override func paste(_ sender: Any) {
        noteManualInputMutation()
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        if workInputRestriction?() != nil {
            _ = pasteHeldDraft(text)
            return
        }
        deleteMouseSelectionBeforePaste()
        let empty = inputEditTarget(for: .clearInput)?.0.hasDraft == false
        if !holds(.paste(text)) {
            super.paste(sender)
        }
        recordUserPaste(text, intoEmptyDraft: empty)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        // AppKit can commit IME text without another key down. Programmatic send bypasses this.
        noteManualInputMutation()
        super.insertText(string, replacementRange: replacementRange)
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        metalFramePacer?.inputLatency.output()
        if !isOutputTraceReleased {
            outputTrace.append(slice)
        }
        if cachedModeTrace != nil {
            cachedModeTrace?.append(slice)
        }
        mouseSelection.noteReceived(slice)
        waitForParserIfBehind()
        let parsesOnQueue = engine.parsesInBackground && !headlessLagsRenderer
        feedHeadless(slice)
        meterHeadlessParse(slice.count, queued: parsesOnQueue)
        if isRendererActive {
            if isRendererReplayInProgress {
                appendRendererReplayCatchUp(slice)
            } else {
                super.dataReceived(slice: slice)
            }
        } else {
            queueRendererOutput(slice)
        }
        diagnosticOutputSequence += 1
        outputActivityHandler?(diagnosticOutputSequence)
        matchDiagnosticMarker(in: slice)
    }

    func setRendererActive(_ active: Bool) {
        guard active != isRendererActive else { return }
        isRendererActive = active
        guard active else {
            noteRendererScrollAnchor()
            rendererReveal = nil
            rendererNeedsFullReplay = rendererNeedsFullReplay || isRendererReplayInProgress
            cancelRendererReplay()
            disableMetalRenderer()
            scheduleRendererPooling()
            return
        }

        cancelRendererPooling()
        rendererReveal = TerminalRendererReveal(startedAt: .now)
        beginRendererReplay(hydrating: true)
        rendererScrollAnchor = nil
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        noteDiagnosticKeyboardState(source: .checkpoint)
        activateMetalRenderer()
    }
}

extension CockpitTerminalView {
    func resetSession(scrollbackLines: Int) {
        typedSinceSubmit = ""
        userInputProvenance = .init()
        hostStream?.detach()
        hostStream = nil
        hostStreamSize = nil
        heldInput = nil
        self.scrollbackLines = scrollbackLines
        resetHeadlessLag()
        rendererScrollAnchor = nil
        cancelRendererPooling()
        cancelRendererReplay()
        if !isRendererActive {
            // A restored tile starts hidden; its timer must outlive this reset.
            scheduleRendererPooling()
        }
        rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
        rendererNeedsFullReplay = false
        outputTrace = TerminalReplayTrace(capacity: outputTrace.capacity)
        cachedModeTrace = nil
        isOutputTraceReleased = false
        isOutputTraceTruncated = false
        replaySkipUntilOffset = nil
        launchGeneration += 1
        headless.reset(scrollback: scrollbackLines)
        terminal.resetToInitialState()
        terminal.changeScrollback(scrollbackLines)
    }
}

/// Diagnostic output marker; in this file for its private state.
extension CockpitTerminalView {
    /// Output that bypassed `dataReceived` (a reattach replay, TC#84) still counts as a change.
    func noteOutputActivity() {
        diagnosticOutputSequence += 1
        outputActivityHandler?(diagnosticOutputSequence)
    }

    func setDiagnosticOutputMarker(_ marker: String?) {
        diagnosticMarker = marker.map { Data($0.utf8) }
        diagnosticTail.removeAll(keepingCapacity: false)
        didSeeDiagnosticMarker = false
    }

    private func matchDiagnosticMarker(in bytes: ArraySlice<UInt8>) {
        guard let diagnosticMarker, !didSeeDiagnosticMarker else { return }
        var candidate = diagnosticTail
        candidate.append(contentsOf: bytes)
        didSeeDiagnosticMarker = candidate.range(of: diagnosticMarker) != nil
        let tailLength = max(0, diagnosticMarker.count - 1)
        diagnosticTail = tailLength == 0 ? Data() : Data(candidate.suffix(tailLength))
    }
}
