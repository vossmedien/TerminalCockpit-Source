import AppKit
import Foundation
import TerminalAPI

public extension SwiftTermSession {
    /// The caller must pass this engine's actual Cockpit session ID. Only the owned fixture is allowed.
    @discardableResult
    func setDiagnosticKeyboardFocusProbe(sessionID: UUID, enabled: Bool) -> Bool {
        terminalView.diagnosticKeyboardProbe = nil
        if CockpitTerminalView.diagnosticKeyboardView === terminalView {
            CockpitTerminalView.diagnosticKeyboardView = nil
        }
        guard enabled, sessionID == TerminalKeyboardFocusProbe.fixtureID else { return false }
        CockpitTerminalView.diagnosticKeyboardView?.diagnosticKeyboardProbe = nil
        terminalView.diagnosticKeyboardProbe = TerminalKeyboardFocusProbe(sessionID: sessionID)
        CockpitTerminalView.diagnosticKeyboardView = terminalView
        terminalView.noteDiagnosticKeyboardState(source: .checkpoint)
        return true
    }

    var diagnosticKeyboardFocusSnapshot: TerminalKeyboardFocusSnapshot? {
        terminalView.diagnosticKeyboardProbe?.snapshot
    }

    /// Lets composition read the one opted-in fixture without retaining or exposing its engine.
    static func keyboardFocusSnapshot(for sessionID: UUID) -> TerminalKeyboardFocusSnapshot? {
        guard sessionID == TerminalKeyboardFocusProbe.fixtureID,
              let probe = CockpitTerminalView.diagnosticKeyboardView?.diagnosticKeyboardProbe,
              probe.sessionID == sessionID else { return nil }
        return probe.snapshot
    }

    /// Explicit metadata-only checkpoints also capture focus outside the fixture terminal.
    func recordDiagnosticKeyboardFocusCheckpoint() {
        terminalView.noteDiagnosticKeyboardState(source: .checkpoint)
    }

    /// Enables a bounded marker-only probe for performance diagnostics without exposing terminal output.
    func setDiagnosticOutputMarker(_ marker: String?) {
        terminalView.setDiagnosticOutputMarker(marker)
    }

    var didSeeDiagnosticOutputMarker: Bool {
        terminalView.didSeeDiagnosticMarker
    }

    var diagnosticOutputSequence: Int {
        terminalView.diagnosticOutputSequence
    }

    var diagnosticReplayByteCount: Int {
        terminalView.diagnosticReplayByteCount
    }

    var diagnosticReplayByteCapacity: Int {
        terminalView.diagnosticReplayByteCapacity
    }

    /// The child's environment: the configured values over the app's own, or the configured
    /// values alone when the launch leaves keys out on purpose.
    internal static func processEnvironment(
        for configuration: TerminalLaunchConfiguration,
        base: [String: String] = ProcessInfo.processInfo.environment,
    ) -> [String] {
        var environment = configuration.inheritsEnvironment ? base : [:]
        environment.merge(configuration.environment) { _, override in override }
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        return environment.map { "\($0.key)=\($0.value)" }.sorted()
    }
}

public enum TerminalKeyboardDiagnosticSource: String, Codable, Sendable {
    case checkpoint, keyDown, keyUp, renderer, headless
}

public enum TerminalKeyboardPacketClass: String, Codable, Sendable {
    case cursorReport, keyboardReport, keyboardModeReply, focusReport, mouseReport, other
}

public enum TerminalKeyboardInputClass: String, Codable, Sendable {
    case character, delete, navigation, submit
}

public enum TerminalKeyboardFocusOwner: String, Codable, Sendable {
    case fixture, otherTerminal, other, none, detached
}

public struct TerminalKeyboardFocusRecord: Codable, Equatable, Sendable {
    public let sequence: Int
    public let capturedAt: Date
    public let source: TerminalKeyboardDiagnosticSource
    public let packetClass: TerminalKeyboardPacketClass?
    public let inputClass: TerminalKeyboardInputClass?
    public let suppressed: Bool?
    public let rendererFlags: Int
    public let headlessFlags: Int?
    public let rendererAlternate: Bool
    public let headlessAlternate: Bool?
    public let replayGeneration: Int
    public let replayInProgress: Bool
    public let feedingReplay: Bool
    public let rendererActive: Bool
    public let focusOwner: TerminalKeyboardFocusOwner
    public let terminalHasFocus: Bool
    public let keyWindow: Bool
}

public struct TerminalKeyboardFocusSnapshot: Codable, Sendable {
    public let sessionID: UUID
    public let isCapturing: Bool
    public let capacity: Int
    public let droppedRecords: Int
    public let records: [TerminalKeyboardFocusRecord]
}

@MainActor
final class TerminalKeyboardFocusProbe {
    static let fixtureID = UUID(uuidString: "7B2785B9-D278-41D7-9E0B-C758F32FD090")
    static let capacity = 128
    let sessionID: UUID
    private let deadline: ContinuousClock.Instant
    private(set) var sequence = 0
    private(set) var droppedRecords = 0
    private(set) var records: [TerminalKeyboardFocusRecord] = []

    init(sessionID: UUID, lifetime: Duration = .seconds(180)) {
        self.sessionID = sessionID
        deadline = ContinuousClock.now.advanced(by: lifetime)
    }

    var isCapturing: Bool {
        ContinuousClock.now < deadline
    }

    var snapshot: TerminalKeyboardFocusSnapshot {
        .init(
            sessionID: sessionID,
            isCapturing: isCapturing,
            capacity: Self.capacity,
            droppedRecords: droppedRecords,
            records: records,
        )
    }

    func append(_ record: TerminalKeyboardFocusRecord) {
        guard isCapturing else { return }
        if records.count == Self.capacity {
            records.removeFirst()
            droppedRecords += 1
        }
        records.append(record)
        sequence += 1
    }
}

extension CockpitTerminalView {
    var diagnosticFocusOwner: TerminalKeyboardFocusOwner {
        guard let window else { return .detached }
        guard let responder = window.firstResponder else { return .none }
        if responder === self {
            return .fixture
        }
        return responder is CockpitTerminalView ? .otherTerminal : .other
    }

    func noteDiagnosticKeyboardState(
        source: TerminalKeyboardDiagnosticSource, packetClass: TerminalKeyboardPacketClass? = nil,
        inputClass: TerminalKeyboardInputClass? = nil, suppressed: Bool? = nil,
    ) {
        guard let probe = diagnosticKeyboardProbe, probe.isCapturing else { return }
        probe.append(.init(
            sequence: probe.sequence, capturedAt: Date(), source: source, packetClass: packetClass,
            inputClass: inputClass, suppressed: suppressed,
            rendererFlags: terminal.keyboardEnhancementFlags.rawValue,
            headlessFlags: withStateTerminal(\.keyboardEnhancementFlags.rawValue),
            rendererAlternate: terminal.isCurrentBufferAlternate,
            headlessAlternate: withStateTerminal(\.isCurrentBufferAlternate),
            replayGeneration: rendererReplayGeneration, replayInProgress: isRendererReplayInProgress,
            feedingReplay: isFeedingReplay, rendererActive: isRendererActive,
            focusOwner: diagnosticFocusOwner, terminalHasFocus: hasFocus, keyWindow: window?.isKeyWindow == true,
        ))
    }

    func noteDiagnosticPacket(
        _ data: ArraySlice<UInt8>, source: TerminalKeyboardDiagnosticSource, suppressed: Bool,
    ) {
        guard diagnosticKeyboardProbe?.isCapturing == true else { return }
        noteDiagnosticKeyboardState(
            source: source,
            packetClass: Self.diagnosticPacketClass(data),
            suppressed: suppressed,
        )
    }

    /// Only a fixed packet class leaves this function; no bytes, lengths or numeric parameters are retained.
    static func diagnosticPacketClass(_ data: ArraySlice<UInt8>) -> TerminalKeyboardPacketClass {
        guard (3 ... 64).contains(data.count) else { return .other }
        if isMouseReport(data) {
            return .mouseReport
        }
        guard data.starts(with: [0x1B, 0x5B]), let last = data.last else { return .other }
        let body = data.dropFirst(2).dropLast()
        if body.isEmpty, last == 0x49 || last == 0x4F {
            return .focusReport
        }
        guard !body.isEmpty, body.allSatisfy({ (0x30 ... 0x39).contains($0) || [0x3A, 0x3B, 0x3F].contains($0) })
        else { return .other }
        if last == 0x52 {
            return .cursorReport
        }
        if last == 0x75 {
            return body.first == 0x3F ? .keyboardModeReply : .keyboardReport
        }
        return .other
    }
}
