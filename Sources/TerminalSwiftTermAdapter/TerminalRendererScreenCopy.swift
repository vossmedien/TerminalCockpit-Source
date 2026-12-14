import SwiftTerm

/// The headless emulator's normal screen at one moment, for a renderer shown again (TC#83). It is
/// taken on the parse queue; the lines are clones, so the main thread applies them without
/// reading anything the queue still writes. The alternate screen is not copied: SwiftTerm hides
/// the normal buffer behind it, so such a tile keeps the replay of its recorded output.
struct TerminalRendererScreenCopy {
    /// The public state a renderer must match after the copy; a mismatch falls back to the replay.
    struct Modes: Equatable {
        var keyboardFlags: Int
        var bracketedPaste: Bool
        var mouseMode: Terminal.MouseMode
        var applicationCursor: Bool
        var alternate: Bool
        var attribute: Attribute

        init(_ terminal: Terminal) {
            keyboardFlags = Int(terminal.keyboardEnhancementFlags.rawValue)
            bracketedPaste = terminal.bracketedPasteMode
            mouseMode = terminal.mouseMode
            applicationCursor = terminal.applicationCursor
            alternate = terminal.isCurrentBufferAlternate
            attribute = terminal.currentAttribute
        }
    }

    /// A cell holding a grapheme cluster: its code indexes a table of the emulator that made it.
    struct Cluster {
        let line: Int
        let column: Int
        let character: Character
    }

    let columns: Int
    let rows: Int
    let linesTrimmed: Int
    let lines: [BufferLine]
    let clusters: [Cluster]
    let cursor: (x: Int, y: Int)
    let scrollRegion: (top: Int, bottom: Int)
    let margins: (left: Int, right: Int)
    let saved: (x: Int, y: Int, attribute: Attribute)
    let modes: Modes

    init?(capturing terminal: Terminal) {
        guard !terminal.isCurrentBufferAlternate else { return nil }
        let buffer = terminal.buffer
        var lines: [BufferLine] = []
        var clusters: [Cluster] = []
        while let line = terminal.getScrollInvariantLine(row: buffer.totalLinesTrimmed + lines.count) {
            let copy = BufferLine(from: line)
            for column in 0 ..< copy.count where !copy[column].isSimpleRune {
                clusters.append(Cluster(
                    line: lines.count, column: column, character: terminal.getCharacter(for: copy[column]),
                ))
            }
            lines.append(copy)
        }
        guard lines.count >= terminal.rows else { return nil }
        columns = terminal.cols
        rows = terminal.rows
        linesTrimmed = buffer.totalLinesTrimmed
        self.lines = lines
        self.clusters = clusters
        cursor = (buffer.x, buffer.y)
        scrollRegion = (buffer.scrollTop, buffer.scrollBottom)
        margins = (buffer.marginLeft, buffer.marginRight)
        saved = (buffer.savedX, buffer.savedY, buffer.savedAttr)
        modes = Modes(terminal)
    }

    /// Scroll-invariant number of the first line of the screen (the bottom scroll position).
    var screenTop: Int {
        linesTrimmed + lines.count - rows
    }

    /// Writes this copy into `terminal`, which already holds the replayed modes and exactly as
    /// many lines; returns false when they do not line up.
    func apply(to terminal: Terminal) -> Bool {
        guard terminal.cols == columns, terminal.rows == rows,
              Self.lineCount(terminal) == lines.count else { return false }
        let top = terminal.buffer.totalLinesTrimmed
        // `copyFrom` leaves out a line's images and double-size mode; a recording with either
        // keeps the replay (`TerminalRendererModeTrace.Scan.needsReplay`).
        for (index, line) in lines.enumerated() {
            terminal.getScrollInvariantLine(row: top + index)?.copyFrom(line: line)
        }
        for cluster in clusters {
            guard let line = terminal.getScrollInvariantLine(row: top + cluster.line) else { continue }
            // Only the code changes: the cell keeps its hyperlink and its OSC 133 content.
            var cell = line[cluster.column]
            terminal.updateCharData(&cell, char: cluster.character, size: Int32(cell.width))
            line[cluster.column] = cell
        }
        let buffer = terminal.buffer
        buffer.x = cursor.x
        buffer.y = cursor.y
        buffer.scrollTop = scrollRegion.top
        buffer.scrollBottom = scrollRegion.bottom
        buffer.marginLeft = margins.left
        buffer.marginRight = margins.right
        buffer.savedX = saved.x
        buffer.savedY = saved.y
        buffer.savedAttr = saved.attribute
        return Modes(terminal) == modes
    }

    /// Lines held by the active buffer, scrollback included; SwiftTerm exposes only lookups.
    static func lineCount(_ terminal: Terminal) -> Int {
        let top = terminal.buffer.totalLinesTrimmed
        var low = 0
        var high = 1
        while terminal.getScrollInvariantLine(row: top + high) != nil {
            low = high
            high *= 2
        }
        while high - low > 1 {
            let middle = (low + high) / 2
            if terminal.getScrollInvariantLine(row: top + middle) != nil {
                low = middle
            } else {
                high = middle
            }
        }
        return terminal.getScrollInvariantLine(row: top) == nil ? 0 : low + 1
    }
}

/// Select Graphic Rendition that recreates `attribute` from the default one, so output that
/// continues a coloured run after the copy keeps its colour.
enum TerminalAttributeSGR {
    static func bytes(for attribute: Attribute) -> [UInt8] {
        var parameters = ["0"]
        let styles: [(CharacterStyle, String)] = [
            (.bold, "1"), (.dim, "2"), (.italic, "3"), (.blink, "5"),
            (.inverse, "7"), (.invisible, "8"), (.crossedOut, "9"),
        ]
        parameters += styles.filter { attribute.style.contains($0.0) }.map(\.1)
        if attribute.style.contains(.underline) || attribute.underlineStyle != .none {
            let style = attribute.underlineStyle
            parameters.append(style == .none || style == .single ? "4" : "4:\(style.rawValue)")
        }
        parameters += color(attribute.fg, base: 38)
        parameters += color(attribute.bg, base: 48)
        if let underline = attribute.underlineColor {
            parameters += color(underline, base: 58)
        }
        return Array("\u{1B}[\(parameters.joined(separator: ";"))m".utf8)
    }

    private static func color(_ color: Attribute.Color, base: Int) -> [String] {
        switch color {
        case let .ansi256(code): ["\(base)", "5", "\(code)"]
        case let .trueColor(red, green, blue): ["\(base)", "2", "\(red)", "\(green)", "\(blue)"]
        case .defaultColor, .defaultInvertedColor: []
        }
    }
}
