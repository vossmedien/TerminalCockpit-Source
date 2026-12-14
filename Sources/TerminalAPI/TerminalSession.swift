import AppKit
import Foundation

/// Receives lifecycle events without depending on a concrete terminal engine.
@MainActor
public protocol TerminalSessionDelegate: AnyObject {
    func terminalSession(_ session: any TerminalSession, didReceive event: TerminalEvent)
}

/// The replaceable boundary between product features and a native terminal engine.
@MainActor
public protocol TerminalSession: AnyObject {
    var surface: NSView { get }
    var delegate: (any TerminalSessionDelegate)? { get set }
    var isRunning: Bool { get }
    var processIdentifier: Int32? { get }
    var isSurfaceActive: Bool { get }
    /// The host session key while the process runs in the persistent host (ADR 0028).
    var persistenceKey: String? { get }
    /// The last start showed a process that already ran in the persistent host: no new process.
    var didReattach: Bool { get }

    func start(configuration: TerminalLaunchConfiguration) throws
    func start(preparedConfiguration: PreparedTerminalLaunchConfiguration) throws
    func send(_ data: Data) throws
    func sendPastedText(_ text: String) throws
    /// Sends "cursor down" encoded for the terminal's current cursor-key mode.
    func sendCursorDown() throws
    /// Files and image data dropped onto the terminal surface; nil disables dropping.
    var fileDropHandler: (@MainActor ([URL], [Data]) -> Bool)? { get set }
    /// Asked when the user presses Return in the terminal; returning true consumes the key.
    var submitInterceptor: (@MainActor (String) -> Bool)? { get set }
    /// Checks the user's typed draft before Return is consumed; a reason preserves the draft and its provenance.
    var submitRestriction: (@MainActor (String) -> String?)? { get set }
    /// Manual paste provenance available while the submit interceptor is running.
    var userInputProvenance: TerminalUserInputProvenance? { get }
    /// Blocks project input while keeping native interrupt and app-level controls available.
    var workInputRestriction: (@MainActor () -> String?)? { get set }
    /// Finds the CLI's input box around the caret; nil keeps Mac editing keys as the terminal sends them.
    var inputEditGate: (@MainActor (TerminalCaretSnapshot) -> TerminalInputEditContext?)? { get set }
    /// Runs an editing command in the input box, as its shortcut would; false when it cannot apply.
    func performInputEdit(_ command: TerminalEditCommand) -> Bool
    /// Returns a plain-text snapshot for diagnostics and bounded compatibility tests.
    func snapshotText() -> String
    /// Returns only the rows currently visible in the active terminal viewport.
    func currentViewportText() -> String
    /// Returns the rows the program draws on right now, wherever the user scrolled the view.
    func liveScreenText() -> String
    /// The same rows without text drawn dim: hints and suggestions a CLI shows in its input line
    /// (Claude's predicted next prompt), which nobody typed.
    func liveTypedScreenText() -> String
    /// The screen text follows the program as drawn in the tile. False for a tile out of view:
    /// its text then comes from a fixed-size mirror that does not follow a full-screen TUI.
    var showsLiveScreen: Bool { get }
    /// When the user last pressed a key in this terminal, if the surface tracks it.
    func lastUserKeystroke() -> Date?
    /// Monotone generation for manual key/paste/edit/drop mutations; programmatic input does not advance it.
    /// Unsupported or exhausted counters return nil, so an owned paste cannot acquire submission authority.
    var userInputGeneration: UInt64? { get }
    /// Activates or suspends continuous renderer updates without changing the PTY process.
    func setSurfaceActive(_ active: Bool)
    /// Updates terminal glyph and cell metrics without restarting the PTY process.
    func setFontSize(_ size: CGFloat)
    func resizeSurface(to size: CGSize)
    /// Redraws the same live PTY without submitting input or replacing its process/thread/goal.
    /// Unsupported engines throw rather than report an update that did not happen.
    func refreshSurface() async throws
    func focus()
    func interrupt() throws
    func terminate()
    func forceTerminate()
}

public extension TerminalSession {
    func refreshSurface() async throws {
        throw TerminalError.refreshUnavailable
    }

    var userInputGeneration: UInt64? {
        nil
    }

    var userInputProvenance: TerminalUserInputProvenance? {
        nil
    }

    var persistenceKey: String? {
        nil
    }

    var didReattach: Bool {
        false
    }

    var workInputRestriction: (@MainActor () -> String?)? {
        get { nil }
        // swiftlint:disable:next unused_setter_value
        set {}
    }

    func start(preparedConfiguration: PreparedTerminalLaunchConfiguration) throws {
        try start(configuration: preparedConfiguration.configuration)
    }

    func currentViewportText() -> String {
        snapshotText()
    }

    func liveScreenText() -> String {
        currentViewportText()
    }

    func liveTypedScreenText() -> String {
        liveScreenText()
    }

    var showsLiveScreen: Bool {
        true
    }

    func lastUserKeystroke() -> Date? {
        nil
    }

    func sendPastedText(_ text: String) throws {
        try send(Data(text.utf8))
    }

    /// Always the normal-mode sequence: Claude Code's prompts ignore the application-mode one
    /// even while the terminal is in application cursor mode.
    func sendCursorDown() throws {
        try send(Data([0x1B, 0x5B, 0x42]))
    }

    /// Sessions without a drop-capable surface ignore drop handlers.
    var fileDropHandler: (@MainActor ([URL], [Data]) -> Bool)? {
        get { nil }
        // swiftlint:disable:next unused_setter_value
        set {}
    }

    /// Sessions without a keyboard surface have no Return to intercept.
    var submitInterceptor: (@MainActor (String) -> Bool)? {
        get { nil }
        // swiftlint:disable:next unused_setter_value
        set {}
    }

    var submitRestriction: (@MainActor (String) -> String?)? {
        get { nil }
        // swiftlint:disable:next unused_setter_value
        set {}
    }

    /// Sessions without a keyboard surface have no editing keys to map.
    var inputEditGate: (@MainActor (TerminalCaretSnapshot) -> TerminalInputEditContext?)? {
        get { nil }
        // swiftlint:disable:next unused_setter_value
        set {}
    }

    func performInputEdit(_: TerminalEditCommand) -> Bool {
        false
    }
}
