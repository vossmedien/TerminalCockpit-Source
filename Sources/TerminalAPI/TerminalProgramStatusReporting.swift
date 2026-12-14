import Foundation

/// A terminal that hands on the program status its CLI writes into the output (`OSC 7501`; Codex
/// 0.169 writes it without configuration, TC#80, ADR 0060). The payload is passed as written; reading
/// it belongs to the domain (`AgentSignal.programStatus`). The engine never answers `OSC 7501 ; ?`.
@MainActor
public protocol TerminalProgramStatusReporting: AnyObject {
    /// Called on the main actor once per `OSC 7501` of the running launch, as the program wrote it,
    /// whether or not the tile is visible; recorded output fed again (a replay, a reattached host's
    /// earlier output) reports nothing. Nil stops reporting.
    func setProgramStatusHandler(_ handler: (@MainActor (String) -> Void)?)
}
