/// SwiftTerm's local terminal view answers a BEL byte from the program with the system bell. The
/// renderer replays recorded output after a project switch, a session load or a scroll; a BEL in
/// those bytes belongs to an old frame and woke the user with a wrong tone (1.11.2026). Only the
/// live program rings.
enum TerminalBellPolicy {
    static func rings(isFeedingReplay: Bool, isRendererReplayInProgress: Bool) -> Bool {
        !isFeedingReplay && !isRendererReplayInProgress
    }
}
