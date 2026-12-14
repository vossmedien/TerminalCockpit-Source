import TerminalHostProtocol

public extension HostStartAdmissionClient {
    /// Composition reserves once for this exact local generation, then passes only these closures
    /// into the runtime. No host types, new queue, or reservation are created by the callbacks.
    /// Call begin synchronously after the last await/check and immediately before Process.run.
    /// Call finish only for a known run success/start error, never blindly after a failed begin.
    func runtimeCallbacks(for reservation: HostStartReservation) -> (
        begin: @Sendable () throws -> Void,
        finish: @Sendable () throws -> Void,
    ) {
        let begin: @Sendable () throws -> Void = {
            let current = try self.begin(reservation)
            if current.ticket.state == .waiting {
                throw HostAdmissionClientError.startWaiting
            }
            guard current.ticket.state == .starting else {
                throw HostAdmissionClientError.rejected("local spawn not admitted: \(current.ticket.state.rawValue)")
            }
        }
        let finish: @Sendable () throws -> Void = {
            let current = try self.finish(reservation)
            guard current.ticket.state == .finished else {
                throw HostAdmissionClientError
                    .rejected("local spawn outcome unresolved: \(current.ticket.state.rawValue)")
            }
        }
        return (begin, finish)
    }
}
