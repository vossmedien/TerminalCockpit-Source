/// The mode-setting part of recorded output (TC#83). A renderer shown again copies its cells,
/// cursor, scroll region, margins and colours from the headless emulator. SwiftTerm does not
/// expose every mode (focus reporting, mouse encoding, keypad, charsets, cursor style, the kitty
/// flag stack), so those come from replaying only these sequences of `outputTrace`, in their
/// order: a few hundred bytes instead of up to 2 MiB of output. The public modes are compared
/// afterwards.
///
/// Kept: DECSET/DECRST and SM/RM (without synchronized output, 2026), kitty keyboard push, pop
/// and set, xterm key modifiers (`CSI > … m`), cursor style, soft and full reset, keypad modes,
/// charset designations and shifts, titles, working directory, palette and the open hyperlink
/// (OSC 0–2, 4, 7, 8, 10–12, 104, 110–112). Everything else, including text and cursor motion,
/// is dropped.
///
/// The scan runs SwiftTerm's own state machine (`TerminalTraceParser`), so a sequence counts
/// exactly when SwiftTerm dispatches it, controls count where SwiftTerm executes them, and a
/// recording that ends inside a sequence or a UTF-8 character leaves those bytes `pending`
/// (reviews of TC#83).
enum TerminalRendererModeTrace {
    /// What a renderer rebuilt from the headless copy takes from the recording.
    struct Scan: Equatable {
        /// The kept mode changes, in their order.
        var modes: [UInt8] = []
        /// The start of the sequence or character the recording ends inside, without controls
        /// the emulator already ran. Fed after the copy, the renderer's parser waits where the
        /// headless one waits, so the next chunk continues both the same way.
        var pending: [UInt8] = []
        /// State the copy cannot carry because SwiftTerm keeps it internal: images and
        /// double-size lines (line fields), own tab stops and OSC 133 prompt groups with their
        /// origin row, click mode and input state (buffer fields). Such a tile keeps the replay.
        var needsReplay = false
    }

    private static let escape: UInt8 = 0x1B
    private static let keptOSC: Set<Int> = [0, 1, 2, 4, 7, 8, 10, 11, 12, 104, 110, 111, 112]

    static func extract(_ bytes: [UInt8]) -> [UInt8] {
        scan(bytes).modes
    }

    static func scan(_ bytes: [UInt8]) -> Scan {
        var parser = TerminalTraceParser()
        var recorder = Recorder()
        for byte in bytes {
            parser.feed(byte, into: &recorder)
        }
        let pending = parser.pending
        return Scan(
            modes: recorder.modes,
            pending: pending.isEmpty ? recorder.pendingCharacter : pending,
            needsReplay: recorder.outsideCells || recorder.tabStops,
        )
    }

    /// Collects what SwiftTerm's parser dispatches. Supports bounded ring storage for incremental
    /// accumulation (`maxModesBytes != nil`) and unbounded one-shot scanning (`maxModesBytes == nil`).
    struct Recorder: TerminalTraceParserSink {
        private let maxModesBytes: Int?
        private let resetClearsModes: Bool
        private var modeChunks: [[UInt8]] = []
        private var modeChunkHead = 0
        private var modesByteCount = 0
        var outsideCells = false
        var tabStops = false
        /// The UTF-8 character printed text ends inside. SwiftTerm holds its bytes back across
        /// chunks and controls; an escape sequence drops them.
        private var character: [UInt8] = []
        private var missing = 0

        init(maxModesBytes: Int? = nil, resetClearsModes: Bool = false) {
            self.maxModesBytes = maxModesBytes
            self.resetClearsModes = resetClearsModes
        }

        var modes: [UInt8] {
            modeChunks.dropFirst(modeChunkHead).flatMap(\.self)
        }

        var pendingCharacter: [UInt8] {
            missing > 0 ? character : []
        }

        private mutating func appendModes(_ bytes: [UInt8]) {
            guard !bytes.isEmpty else { return }
            if let limit = maxModesBytes {
                guard bytes.count <= limit else { return }
                while modesByteCount + bytes.count > limit, modeChunkHead < modeChunks.count {
                    modesByteCount -= modeChunks[modeChunkHead].count
                    modeChunks[modeChunkHead] = []
                    modeChunkHead += 1
                }
                if modeChunkHead >= 64, modeChunkHead * 2 >= modeChunks.count {
                    modeChunks.removeFirst(modeChunkHead)
                    modeChunkHead = 0
                }
            }
            modeChunks.append(bytes)
            modesByteCount += bytes.count
        }

        /// SO and SI shift charsets; C1 HTS (0x88, run inside a sequence) sets a tab stop.
        mutating func execute(_ code: UInt8) {
            if code == 0x0E || code == 0x0F {
                appendModes([code])
            }
            if code == 0x88 {
                tabStops = true
            }
        }

        mutating func print(_ byte: UInt8) {
            if missing > 0 {
                missing -= 1
                character.append(byte)
                return
            }
            missing = TerminalRendererModeTrace.utf8Length(byte) - 1
            character = [byte]
        }

        mutating func resetPrint() {
            missing = 0
            character = []
        }

        mutating func escape(_ sequence: [UInt8]) {
            if resetClearsModes, sequence == [UInt8(ascii: "c")] {
                modeChunks.removeAll(keepingCapacity: false)
                modeChunkHead = 0
                modesByteCount = 0
                tabStops = false
                return
            }
            if let kept = TerminalRendererModeTrace.keptEscape(sequence) {
                appendModes(kept)
            }
            switch sequence {
            case [UInt8(ascii: "H")]: tabStops = true
            case [UInt8(ascii: "c")]: tabStops = false // a full reset restores the default stops
            case [UInt8(ascii: "#"), UInt8(ascii: "3")], [UInt8(ascii: "#"), UInt8(ascii: "4")],
                 [UInt8(ascii: "#"), UInt8(ascii: "6")]: outsideCells = true
            default: break
            }
        }

        mutating func controlSequence(_ body: [UInt8]) {
            if let kept = TerminalRendererModeTrace.keptControlSequence(body) {
                appendModes(kept)
            }
            if body.last == UInt8(ascii: "g") {
                tabStops = true
            }
        }

        mutating func string(_ introducer: UInt8, _ data: [UInt8]) {
            guard introducer == UInt8(ascii: "]") else {
                outsideCells = outsideCells || data.first == UInt8(ascii: "G") // kitty graphics
                return
            }
            let command = String(bytes: data.prefix { $0 != UInt8(ascii: ";") }, encoding: .utf8).flatMap { Int($0) }
            let content = data.drop { $0 != UInt8(ascii: ";") }.dropFirst()
            if let command, TerminalRendererModeTrace.keptOSC.contains(command) {
                appendModes([TerminalRendererModeTrace.escape, UInt8(ascii: "]")] + data + [0x07])
            }
            let image = command == 1337 && ["File=", "MultipartFile="].contains { content.starts(with: $0.utf8) }
            outsideCells = outsideCells || image || command == 133 // semantic prompts
        }

        /// Sixel: `DCS … q` without intermediates.
        mutating func deviceControl(collect: [UInt8], final: UInt8) {
            outsideCells = outsideCells || (collect.isEmpty && final == UInt8(ascii: "q"))
        }
    }

    /// Charset designations (`ESC ( B`, also `- . /`), default charset (`ESC % G`), 7/8-bit
    /// controls (`ESC SP F`), keypad modes, full reset and the locking shifts LS2/LS3/LS1R-LS3R.
    private static func keptEscape(_ sequence: [UInt8]) -> [UInt8]? {
        guard let final = sequence.last else { return nil }
        switch sequence.count {
        case 1: return "=>cno|}~".utf8.contains(final) ? [escape] + sequence : nil
        case 2: return "()*+-./% ".utf8.contains(sequence[0]) ? [escape] + sequence : nil
        default: return nil
        }
    }

    private static func keptControlSequence(_ body: [UInt8]) -> [UInt8]? {
        guard let final = body.last else { return nil }
        let parameters = body.dropLast()
        let prefix = parameters.first
        let keeps: Bool
        switch final {
        case UInt8(ascii: "h"), UInt8(ascii: "l"): return modeChange(parameters, final: final)
        case UInt8(ascii: "u"): keeps = [UInt8(ascii: ">"), UInt8(ascii: "<"), UInt8(ascii: "=")].contains(prefix)
        case UInt8(ascii: "m"): keeps = prefix == UInt8(ascii: ">")
        case UInt8(ascii: "q"): keeps = parameters.last == UInt8(ascii: " ")
        case UInt8(ascii: "p"): keeps = parameters.elementsEqual([UInt8(ascii: "!")])
        default: keeps = false
        }
        return keeps ? [escape, UInt8(ascii: "[")] + body : nil
    }

    /// The modes of one DECSET/DECRST or SM/RM without synchronized output, which the headless
    /// emulator never enters; the other modes of a combined list (`CSI ? 2026 ; 1004 h`) stay.
    private static func modeChange(_ parameters: ArraySlice<UInt8>, final: UInt8) -> [UInt8]? {
        let isPrivate = parameters.first == UInt8(ascii: "?")
        let modes = parameters.dropFirst(isPrivate ? 1 : 0)
            .split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
            .filter { !$0.elementsEqual("2026".utf8) }
        guard !modes.isEmpty else { return nil }
        let list = Array(modes.joined(separator: [UInt8(ascii: ";")]))
        return [escape, UInt8(ascii: "[")] + (isPrivate ? [UInt8(ascii: "?")] : []) + list + [final]
    }

    private static func utf8Length(_ lead: UInt8) -> Int {
        switch lead {
        case 0xC2 ... 0xDF: 2
        case 0xE0 ... 0xEF: 3
        case 0xF0 ... 0xF4: 4
        default: 1
        }
    }
}
