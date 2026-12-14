import Darwin

enum ProcessExitStatus {
    static func normalize(waitStatus: Int32?) -> Int32? {
        guard let waitStatus else { return nil }
        let signal = waitStatus & 0x7F

        if signal == 0 {
            return (waitStatus >> 8) & 0xFF
        }
        if signal != 0x7F {
            return 128 + signal
        }
        return nil
    }

    /// SwiftTerm reads the status once with `waitpid(WNOHANG)`; a child that is not reapable yet
    /// leaves it at 0 and the real exit code is lost. A child SwiftTerm already reaped answers
    /// "no child" at once, so the normal path costs nothing; otherwise wait up to 1 s for it.
    static func recover(waitStatus: Int32?, processIdentifier: Int32?) -> Int32? {
        guard waitStatus == 0, let processIdentifier, processIdentifier > 0 else { return waitStatus }
        for _ in 0 ..< 100 {
            var status: Int32 = 0
            let result = waitpid(processIdentifier, &status, WNOHANG)
            if result == processIdentifier {
                return status
            }
            if result == -1 {
                break
            }
            usleep(10000)
        }
        return waitStatus
    }
}
