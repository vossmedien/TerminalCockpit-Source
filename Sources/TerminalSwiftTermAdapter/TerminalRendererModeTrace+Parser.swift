/// What the mode-trace scan learns from SwiftTerm's parser, in the order SwiftTerm acts:
/// `dispatchExecute`, printed bytes, `printStateReset` (an escape, a string end or an unhook
/// drops a partial character), `dispatchEsc` (intermediates and final), `dispatchCsi`
/// (parameters, intermediates and final, without controls), `dispatchOsc`/`dispatchApc` and
/// `dispatchDcs` (intermediates and final of a device control string).
protocol TerminalTraceParserSink {
    mutating func execute(_ code: UInt8)
    mutating func print(_ byte: UInt8)
    mutating func resetPrint()
    mutating func escape(_ sequence: [UInt8])
    mutating func controlSequence(_ body: [UInt8])
    mutating func string(_ introducer: UInt8, _ data: [UInt8])
    mutating func deviceControl(collect: [UInt8], final: UInt8)
}

/// SwiftTerm 1.19.0's `EscapeSequenceParser` for the scan (review of TC#83): the transition
/// table is built by the same rules in the same order (`buildVt500TransitionTable`, where `r` is
/// half-open) and `feed` follows `parse`, including the OSC/APC run that skips controls, the
/// error rule for bytes from 0xA0 and the parameter limit. Line numbers refer to that file.
struct TerminalTraceParser {
    enum State: UInt8, CaseIterable {
        case ground, escape, escapeIntermediate, csiEntry, csiParam, csiIntermediate, csiIgnore
        case sosPmString, oscString, apcString
        case dcsEntry, dcsParam, dcsIgnore, dcsIntermediate, dcsPassthrough
    }

    enum Action: UInt8 {
        case ignore, error, print, execute, oscStart, oscPut, oscEnd, csiDispatch, param, collect
        case escDispatch, clear, dcsHook, dcsPut, dcsUnhook
    }

    private static let escapeByte: UInt8 = 0x1B
    private static let maximumParameterCount = 24
    private static let table = TransitionTable.build()
    private static let headerStates: Set<State> = [
        .csiEntry, .csiParam, .csiIntermediate, .dcsEntry, .dcsParam, .dcsIntermediate,
    ]

    private(set) var state = State.ground
    /// Collected bytes after the introducer: parameters, intermediates and the bytes that sent
    /// the sequence to an ignore state; enough to bring a fresh parser to the same state.
    private var body: [UInt8] = []
    private var collect: [UInt8] = []
    private var parameters = 1
    private var parameterLimitExceeded = false
    /// OSC or APC payload, or DCS passthrough data.
    private var data: [UInt8] = []
    /// Inside an `oscPut` run (:863-878), which only BEL, CAN and ESC end.
    private var inStringRun = false

    /// The bytes that bring a fresh parser in the ground state to this state.
    var pending: [UInt8] {
        let escape = Self.escapeByte
        switch state {
        case .ground: return []
        case .escape, .escapeIntermediate: return [escape] + collect
        case .csiEntry, .csiParam, .csiIntermediate, .csiIgnore: return [escape, UInt8(ascii: "[")] + body
        case .sosPmString: return [escape, UInt8(ascii: "X")]
        case .oscString: return [escape, UInt8(ascii: "]")] + data
        case .apcString: return [escape, UInt8(ascii: "_")] + data
        case .dcsEntry, .dcsParam, .dcsIgnore, .dcsIntermediate: return [escape, UInt8(ascii: "P")] + body
        case .dcsPassthrough: return [escape, UInt8(ascii: "P")] + body + data
        }
    }

    mutating func feed(_ code: UInt8, into sink: inout some TerminalTraceParserSink) {
        if state == .ground, code > 0x1F { // :711, printing includes DEL and C1 bytes
            sink.print(code)
            return
        }
        if inStringRun {
            guard code == 0x07 || code == 0x18 || code == Self.escapeByte else {
                if code >= 0x20 {
                    data.append(code)
                }
                return
            }
            inStringRun = false
        }
        let transition = Self.table[Int(state.rawValue) << 8 | Int(min(code, 0xA0))] // :731
        var next = State(rawValue: transition & 15) ?? .ground
        let action = Action(rawValue: transition >> 4) ?? .error
        switch action {
        case .print, .ignore: ignore(code)
        case .execute: sink.execute(code)
        case .error: next = errorState(code)
        case .param, .collect, .csiDispatch, .escDispatch, .clear, .dcsHook:
            sequenceAction(action, code, into: &sink)
        case .oscStart, .oscPut, .oscEnd, .dcsPut, .dcsUnhook:
            if stringAction(action, code, into: &sink) {
                next = .escape
            }
        }
        state = next
    }

    /// Ignored bytes that move a sequence to an ignore state still count for `pending`.
    private mutating func ignore(_ code: UInt8) {
        if Self.headerStates.contains(state), (0x20 ... 0x7E).contains(code) {
            body.append(code)
        }
    }

    /// :751-772: from 0xA0 the ignore states and passthrough stay, everything else (ground
    /// prints before this) returns to ground.
    private mutating func errorState(_ code: UInt8) -> State {
        guard code > 0x9F else { return .ground }
        switch state {
        case .csiIgnore, .dcsIgnore: return state
        case .dcsPassthrough:
            data.append(code)
            return state
        default: return .ground
        }
    }

    private mutating func sequenceAction(
        _ action: Action, _ code: UInt8, into sink: inout some TerminalTraceParserSink,
    ) {
        switch action {
        case .param:
            body.append(code)
            guard code == UInt8(ascii: ";") || code == UInt8(ascii: ":") else { return }
            if parameters >= Self.maximumParameterCount {
                parameterLimitExceeded = true
            } else {
                parameters += 1
            }
        case .collect:
            body.append(code)
            collect.append(code)
        case .csiDispatch:
            if !parameterLimitExceeded {
                sink.controlSequence(body + [code])
            }
        case .escDispatch: sink.escape(collect + [code])
        case .dcsHook:
            body.append(code)
            if !parameterLimitExceeded {
                sink.deviceControl(collect: collect, final: code)
            }
        default:
            clear()
            sink.resetPrint()
        }
    }

    /// True when the action ends in the escape state (:842, :905).
    private mutating func stringAction(
        _ action: Action, _ code: UInt8, into sink: inout some TerminalTraceParserSink,
    ) -> Bool {
        switch action {
        case .oscStart: data = []
        case .oscPut:
            inStringRun = true
            data.append(code)
        case .dcsPut: data.append(code)
        case .oscEnd:
            // :881, :887: CAN and SUB cancel; any other end dispatches a non-empty string.
            if !data.isEmpty, code != 0x18, code != 0x1A {
                sink.string(state == .apcString ? UInt8(ascii: "_") : UInt8(ascii: "]"), data)
            }
            fallthrough
        default:
            clear()
            sink.resetPrint()
            return code == Self.escapeByte
        }
        return false
    }

    private mutating func clear() {
        body = []
        collect = []
        data = []
        parameters = 1
        parameterLimitExceeded = false
        inStringRun = false
    }
}

/// `buildVt500TransitionTable` (:165-293): later rules override earlier ones.
private struct TransitionTable {
    typealias State = TerminalTraceParser.State
    typealias Action = TerminalTraceParser.Action

    private(set) var table = [UInt8](repeating: 0, count: State.allCases.count << 8)
    private static let printables = Array(UInt8(0x20) ..< 0x7F)
    private static let executables = Array(UInt8(0x00) ..< 0x19) + Array(UInt8(0x1C) ..< 0x20)

    static func build() -> [UInt8] {
        var builder = TransitionTable()
        builder.addDefaults()
        builder.addEscapeAndStrings()
        builder.addControlSequences()
        builder.addDeviceControl()
        return builder.table
    }

    private mutating func add(_ codes: some Sequence<UInt8>, _ state: State, _ action: Action, _ next: State) {
        for code in codes {
            table[Int(state.rawValue) << 8 | Int(code)] = action.rawValue << 4 | next.rawValue
        }
    }

    private mutating func add(_ code: UInt8, _ state: State, _ action: Action, _ next: State) {
        add([code], state, action, next)
    }

    /// :171-209
    private mutating func addDefaults() {
        for state in State.allCases {
            add(UInt8(0) ... 0xA0, state, .error, .ground)
        }
        add(Self.printables, .ground, .print, .ground)
        for state in State.allCases {
            add([0x18, 0x1A, 0x99, 0x9A], state, .execute, .ground)
            add(UInt8(0x80) ..< 0x90, state, .execute, .ground)
            add(UInt8(0x90) ..< 0x98, state, .execute, .ground)
            add(0x9C, state, .ignore, .ground)
            add(0x1B, state, .clear, .escape)
            add(0x9D, state, .oscStart, .oscString)
            add([0x98, 0x9E], state, .ignore, .sosPmString)
            add(0x9F, state, .oscStart, .apcString)
            add(0x9B, state, .clear, .csiEntry)
            add(0x90, state, .clear, .dcsEntry)
        }
        add(Self.executables, .ground, .execute, .ground)
        add(Self.executables, .escape, .execute, .escape)
        add(0x7F, .escape, .ignore, .escape)
        add(Self.executables, .oscString, .ignore, .oscString)
        add(Self.executables, .apcString, .ignore, .apcString)
        for state in [State.csiEntry, .csiParam, .csiIgnore, .csiIntermediate, .escapeIntermediate] {
            add(Self.executables, state, .execute, state)
            if state != .csiIgnore {
                add(0x7F, state, .ignore, state)
            }
        }
    }

    /// :211-227, :251-257
    private mutating func addEscapeAndStrings() {
        for (introducer, state) in [(UInt8(0x5D), State.oscString), (0x5F, .apcString)] {
            add(introducer, .escape, .oscStart, state)
            add(Self.printables + [0x7F, 0xA0], state, .oscPut, state)
            add([0x9C, 0x1B, 0x18, 0x1A, 0x07], state, .oscEnd, .ground)
            add(UInt8(0x1C) ..< 0x20, state, .ignore, state)
        }
        add([0x58, 0x5E], .escape, .ignore, .sosPmString)
        add(Self.printables + Self.executables + [0x7F], .sosPmString, .ignore, .sosPmString)
        add(0x9C, .sosPmString, .ignore, .ground)
        add(UInt8(0x20) ..< 0x30, .escape, .collect, .escapeIntermediate)
        add(UInt8(0x20) ..< 0x30, .escapeIntermediate, .collect, .escapeIntermediate)
        add(UInt8(0x30) ..< 0x7F, .escapeIntermediate, .escDispatch, .ground)
        let finals = Array(UInt8(0x30) ..< 0x50) + Array(UInt8(0x51) ..< 0x58) + [0x59, 0x5A, 0x5C]
        add(finals + Array(UInt8(0x60) ..< 0x7F), .escape, .escDispatch, .ground)
    }

    /// :229-249
    private mutating func addControlSequences() {
        add(0x5B, .escape, .clear, .csiEntry)
        add(UInt8(0x40) ..< 0x7F, .csiEntry, .csiDispatch, .ground)
        add(Array(UInt8(0x30) ..< 0x3A) + [0x3B], .csiEntry, .param, .csiParam)
        add(UInt8(0x3C) ... 0x3F, .csiEntry, .collect, .csiParam)
        add(Array(UInt8(0x30) ..< 0x3A) + [0x3B, 0x3A], .csiParam, .param, .csiParam)
        add(UInt8(0x40) ..< 0x7F, .csiParam, .csiDispatch, .ground)
        add(UInt8(0x3C) ... 0x3F, .csiParam, .ignore, .csiIgnore)
        add(Array(UInt8(0x20) ..< 0x40) + [0x7F], .csiIgnore, .ignore, .csiIgnore)
        add(UInt8(0x40) ..< 0x7F, .csiIgnore, .ignore, .ground)
        add(UInt8(0x20) ..< 0x30, .csiEntry, .collect, .csiIntermediate)
        add(UInt8(0x20) ..< 0x30, .csiIntermediate, .collect, .csiIntermediate)
        add(UInt8(0x30) ..< 0x40, .csiIntermediate, .ignore, .csiIgnore)
        add(UInt8(0x40) ..< 0x7F, .csiIntermediate, .csiDispatch, .ground)
        add(UInt8(0x20) ..< 0x30, .csiParam, .collect, .csiIntermediate)
    }

    /// :259-289
    private mutating func addDeviceControl() {
        add(0x50, .escape, .clear, .dcsEntry)
        for state in [State.dcsEntry, .dcsParam, .dcsIntermediate, .dcsIgnore] {
            add(Self.executables + [0x7F], state, .ignore, state)
        }
        add(UInt8(0x20) ..< 0x30, .dcsEntry, .collect, .dcsIntermediate)
        add(0x3A, .dcsEntry, .ignore, .dcsIgnore)
        add(Array(UInt8(0x30) ..< 0x3A) + [0x3B], .dcsEntry, .param, .dcsParam)
        add(UInt8(0x3C) ... 0x3F, .dcsEntry, .collect, .dcsParam)
        add(UInt8(0x20) ..< 0x80, .dcsIgnore, .ignore, .dcsIgnore)
        add(Array(UInt8(0x30) ..< 0x3A) + [0x3B], .dcsParam, .param, .dcsParam)
        add([0x3A, 0x3C, 0x3D, 0x3E, 0x3F], .dcsParam, .ignore, .dcsIgnore)
        add(UInt8(0x20) ..< 0x30, .dcsParam, .collect, .dcsIntermediate)
        add(UInt8(0x20) ..< 0x30, .dcsIntermediate, .collect, .dcsIntermediate)
        add(UInt8(0x30) ..< 0x40, .dcsIntermediate, .ignore, .dcsIgnore)
        for state in [State.dcsIntermediate, .dcsParam, .dcsEntry] {
            add(UInt8(0x40) ..< 0x7F, state, .dcsHook, .dcsPassthrough)
        }
        add(Self.executables + Self.printables, .dcsPassthrough, .dcsPut, .dcsPassthrough)
        add(0x7F, .dcsPassthrough, .ignore, .dcsPassthrough)
        add([0x1B, 0x9C], .dcsPassthrough, .dcsUnhook, .ground)
    }
}
