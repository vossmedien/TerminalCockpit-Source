enum LoginProbeLifecycleGuard {
    static func requireReaped(_ reaped: Bool) throws {
        guard reaped else { throw LoginProbeError.processNotReaped }
    }
}
