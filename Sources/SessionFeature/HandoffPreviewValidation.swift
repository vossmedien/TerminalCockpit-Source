import CodexAPI

extension CodexHandoffContext {
    func requirePreviewMatch(_ expected: CodexHandoffContext?) throws {
        guard expected == nil || expected == self else { throw SessionHandoffError.sourceChanged }
    }
}
