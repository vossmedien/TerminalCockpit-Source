import Foundation

@MainActor
public protocol TerminalProgramStatusReporting: AnyObject {
    /// Called on the main actor once per `OSC 7501` of the running launch, as the program wrote it,
    /// whether or not the tile is visible; recorded output fed again (a replay, a reattached host's
    /// earlier output) reports nothing. Nil stops reporting.
    func setProgramStatusHandler(_ handler: (@MainActor (String) -> Void)?)
}
