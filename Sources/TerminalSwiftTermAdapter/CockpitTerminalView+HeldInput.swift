import AppKit
import Darwin
@preconcurrency import SwiftTerm

/// Input of a remote tile that still attaches (ADR 0063). It reaches the stand-in in order once that
/// passes bytes through unchanged; before, its line discipline would echo and interpret them.
enum TerminalHeldInput {
    case bytes([UInt8])
    /// Framed when it is sent: only the replay tells whether the program reads bracketed paste.
    case paste(String)
}

extension CockpitTerminalView {
    /// True when the input waits for the attach instead of going to a process.
    func holds(_ input: TerminalHeldInput) -> Bool {
        guard heldInput != nil else { return false }
        heldInput?.append(input)
        return true
    }

    /// Passes the held input on as soon as the attach client set its terminal raw, which it does after
    /// its own attach; a client that ends first drops it like an ended process.
    func releaseHeldInput() {
        guard heldInput != nil else { return }
        guard process.running else {
            heldInput = nil
            return
        }
        guard !passesBytesThrough else {
            let held = heldInput ?? []
            heldInput = nil
            held.forEach(sendHeld)
            return
        }
        let generation = launchGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(20))
            guard let self, launchGeneration == generation else { return }
            releaseHeldInput()
        }
    }

    private func sendHeld(_ input: TerminalHeldInput) {
        switch input {
        case let .bytes(bytes):
            process.send(data: bytes[...])
        case let .paste(text):
            let bytes = Array(text.utf8)
            let bracketed = withStateTerminal(\.bracketedPasteMode)
            process.send(data: (bracketed
                    ? EscapeSequences.bracketedPasteStart + bytes + EscapeSequences.bracketedPasteEnd : bytes)[...])
        }
    }

    private var passesBytesThrough: Bool {
        var settings = termios()
        return tcgetattr(process.childfd, &settings) == 0 && settings.c_lflag & tcflag_t(ICANON) == 0
    }
}
