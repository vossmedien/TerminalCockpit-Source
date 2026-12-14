import AppKit
import CockpitInboxFeature
import Combine
import Foundation
import SwiftUI

enum TerminalAccessibilitySnapshot {
    /// Poll period of the content refresh; it runs only while VoiceOver is on (stops with it).
    static let refreshInterval: Duration = .milliseconds(400)
    static let maximumSourceCharacters = 8192
    /// Bounded UTF-16 tail avoids a full bridged-NSString grapheme walk; 4× covers normal terminal Unicode.
    private static let maximumSourceUTF16Units = maximumSourceCharacters * 4
    static let maximumLineCharacters = 512
    static let maximumLines = 3
    static let maximumAttentionCharacters = 8192
    static let maximumAttentionLines = 64

    /// Suspends until VoiceOver is on (KVO-backed, no polling); returns early when cancelled.
    @MainActor
    static func waitUntilVoiceOverEnabled(_ states: some Publisher<Bool, Never>) async {
        for await enabled in states.values where enabled {
            return
        }
    }

    static func lines(from snapshot: String) -> [String] {
        sanitized(lines: sourceLines(from: snapshot), maximumLines: maximumLines)
    }

    static func attentionText(from snapshot: String) -> String {
        let currentLines = sanitized(
            lines: sourceLines(from: snapshot),
            maximumLines: maximumAttentionLines,
        )
        return String(currentLines.joined(separator: "\n").suffix(maximumAttentionCharacters))
    }

    static func sanitized(lines: [String]) -> [String] {
        sanitized(lines: lines, maximumLines: maximumLines)
    }

    private static func sanitized(lines: [String], maximumLines: Int) -> [String] {
        var recentLines: [String] = []
        for line in lines.suffix(maximumLines * 8).reversed() {
            let sanitizedLine = sanitized(line)
            guard !sanitizedLine.isEmpty else { continue }
            recentLines.append(sanitizedLine)
            guard recentLines.count < maximumLines else { break }
        }
        return recentLines.reversed()
    }

    private static func sourceLines(from snapshot: String) -> [String] {
        guard !snapshot.isEmpty else { return [] }
        return String(nativeTail(of: snapshot).suffix(maximumSourceCharacters)).split(
            omittingEmptySubsequences: false,
            whereSeparator: \Character.isNewline,
        ).map(String.init)
    }

    /// Copy a bounded `NSString` tail into native storage before preserving the character limit.
    private static func nativeTail(of snapshot: String) -> String {
        let source = snapshot as NSString
        let start = max(0, source.length - maximumSourceUTF16Units)
        let range = source.rangeOfComposedCharacterSequences(
            for: NSRange(location: start, length: source.length - start),
        )
        let tail = source.substring(with: range)
        return String(bytes: tail.utf8, encoding: .utf8) ?? tail
    }
}

struct SessionTerminalAttentionSnapshot: Equatable {
    let outputSequence: Int
    let text: String

    @MainActor
    static func current(for runtime: WorkspaceSessionRuntime?) -> Self {
        runtime?.attention.snapshot ?? Self(outputSequence: 0, text: "")
    }
}

private extension TerminalAccessibilitySnapshot {
    enum EscapeState {
        case plain
        case escape
        case controlSequence
        case operatingSystemCommand
        case operatingSystemCommandEscape
    }

    static func sanitized(_ line: String) -> String {
        let boundedLine = String(line.suffix(maximumLineCharacters * 2))
        var state = EscapeState.plain
        var result = ""

        for scalar in boundedLine.unicodeScalars {
            consume(scalar, state: &state, result: &result)
        }

        let collapsed = result
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
        return String(collapsed.suffix(maximumLineCharacters))
    }

    static func consume(
        _ scalar: Unicode.Scalar,
        state: inout EscapeState,
        result: inout String,
    ) {
        switch state {
        case .plain:
            consumePlain(scalar, state: &state, result: &result)
        case .escape:
            state = stateAfterEscape(scalar)
        case .controlSequence:
            if 0x40 ... 0x7E ~= scalar.value {
                state = .plain
            }
        case .operatingSystemCommand:
            state = stateDuringOperatingSystemCommand(scalar)
        case .operatingSystemCommandEscape:
            state = scalar.value == 0x5C ? .plain : .operatingSystemCommand
        }
    }

    static func consumePlain(
        _ scalar: Unicode.Scalar,
        state: inout EscapeState,
        result: inout String,
    ) {
        switch scalar.value {
        case 0x1B:
            state = .escape
        case 0x09:
            result.append(" ")
        case 0x20 ... 0x7E, 0xA0 ... 0x10FFFF:
            result.unicodeScalars.append(scalar)
        default:
            break
        }
    }

    static func stateAfterEscape(_ scalar: Unicode.Scalar) -> EscapeState {
        switch scalar.value {
        case 0x5B: .controlSequence
        case 0x5D: .operatingSystemCommand
        default: .plain
        }
    }

    static func stateDuringOperatingSystemCommand(_ scalar: Unicode.Scalar) -> EscapeState {
        if scalar.value == 0x07 {
            return .plain
        }
        if scalar.value == 0x1B {
            return .operatingSystemCommandEscape
        }
        return .operatingSystemCommand
    }
}

private struct TerminalAccessibilitySnapshotModifier: ViewModifier {
    let session: WorkspaceSession
    let runtime: WorkspaceSessionRuntime?

    @State private var lines: [String] = []

    func body(content: Content) -> some View {
        content
            .accessibilityValue(accessibilityValue)
            .task(id: runtimeIdentity) {
                await refreshSnapshotLoop()
            }
    }

    private var runtimeIdentity: ObjectIdentifier? {
        runtime.map(ObjectIdentifier.init)
    }

    private var accessibilityValue: String {
        [
            String(localized: "Projekt \(session.project), Account \(session.account)", bundle: .main),
            AccessibilityPresentation.terminalSnapshot(session: session, lines: lines),
        ].joined(separator: ". ")
    }

    @MainActor
    private func refreshSnapshotLoop() async {
        guard let runtime else {
            lines = []
            return
        }
        var observedSequence: Int?
        var hasRefreshed = false

        // Abfrageschleife: ohne VoiceOver wartet sie per KVO auf isVoiceOverEnabled (keine Kosten); mit VoiceOver 2 s je Kachel und Lesen nur bei neuer outputSequence.
        while !Task.isCancelled {
            // The spoken terminal summary only matters with VoiceOver; without it, reading the
            // viewport of every busy tile would relayout the window several times a second.
            guard NSWorkspace.shared.isVoiceOverEnabled else {
                if !lines.isEmpty {
                    lines = []
                }
                hasRefreshed = false
                await TerminalAccessibilitySnapshot.waitUntilVoiceOverEnabled(
                    NSWorkspace.shared.publisher(for: \.isVoiceOverEnabled),
                )
                continue
            }
            let sequence = runtime.lifecycle.outputSequence
            if !hasRefreshed || sequence != observedSequence {
                let nextLines = TerminalAccessibilitySnapshot.lines(from: runtime.lifecycle.currentViewportText)
                if nextLines != lines {
                    lines = nextLines
                }
                observedSequence = sequence
                hasRefreshed = true
            }
            do {
                try await Task.sleep(for: TerminalAccessibilitySnapshot.refreshInterval)
            } catch {
                return
            }
        }
    }
}

extension View {
    func terminalAccessibilitySnapshot(
        session: WorkspaceSession,
        runtime: WorkspaceSessionRuntime?,
    ) -> some View {
        modifier(TerminalAccessibilitySnapshotModifier(session: session, runtime: runtime))
    }
}
