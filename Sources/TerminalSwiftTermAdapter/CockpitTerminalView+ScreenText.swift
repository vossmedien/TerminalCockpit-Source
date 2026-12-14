import Foundation
import SwiftTerm

extension CockpitTerminalView {
    func viewportText() -> String {
        withViewportTerminal(Self.viewportText(of:))
    }

    private static func viewportText(of terminal: Terminal) -> String {
        let firstVisibleRow = max(0, terminal.buffer.yDisp)
        let endVisibleRow = firstVisibleRow + max(0, terminal.rows)
        guard firstVisibleRow < endVisibleRow else { return "" }
        return (firstVisibleRow ..< endVisibleRow).compactMap { row in
            terminal.bufferLine(atRow: row)?.translateToString(
                trimRight: true,
                skipNullCellsFollowingWide: true,
                characterProvider: terminal.getCharacter(for:),
            )
            // Claude and Codex move the cursor over blanks instead of writing them; those cells
            // hold no character and read as NUL, which would glue the words together.
            .replacingOccurrences(of: "\u{0}", with: " ")
        }.joined(separator: "\n")
    }

    /// `omittingDim` blanks cells drawn dim (SGR 2): Claude draws its prompt suggestion that way
    /// after `❯` (probed on 2.1.285, 30.09.2026), a typed draft never.
    func liveScreenText(omittingDim: Bool = false) -> String {
        withViewportTerminal { Self.liveScreenText(of: $0, omittingDim: omittingDim) }
    }

    private static func liveScreenText(of terminal: Terminal, omittingDim: Bool) -> String {
        // The screen is the buffer's last rows; SwiftTerm keeps their start private, so the line
        // count is found by probing the public row access.
        var lineCount = 0
        var upper = 1 << 22
        while lineCount < upper {
            let middle = (lineCount + upper) / 2
            if terminal.bufferLine(atRow: middle) != nil {
                lineCount = middle + 1
            } else {
                upper = middle
            }
        }
        let firstVisibleRow = max(0, lineCount - terminal.rows)
        let endVisibleRow = firstVisibleRow + max(0, terminal.rows)
        guard firstVisibleRow < endVisibleRow else { return "" }
        let character: (CharData) -> Character = omittingDim
            ? { $0.attribute.style.contains(.dim) ? " " : terminal.getCharacter(for: $0) }
            : terminal.getCharacter(for:)
        return (firstVisibleRow ..< endVisibleRow).compactMap { row in
            terminal.bufferLine(atRow: row)?.translateToString(
                trimRight: true,
                skipNullCellsFollowingWide: true,
                characterProvider: character,
            )
            // Claude and Codex move the cursor over blanks instead of writing them; those cells
            // hold no character and read as NUL, which would glue the words together.
            .replacingOccurrences(of: "\u{0}", with: " ")
        }.joined(separator: "\n")
    }
}

public extension SwiftTermSession {
    func liveTypedScreenText() -> String {
        terminalView.liveScreenText(omittingDim: true)
    }
}
