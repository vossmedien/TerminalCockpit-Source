enum TerminalBellPolicy {
    static func rings(isFeedingReplay: Bool, isRendererReplayInProgress: Bool) -> Bool {
        !isFeedingReplay && !isRendererReplayInProgress
    }
}
