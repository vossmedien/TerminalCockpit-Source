import Foundation

/// The managed service of one tile home. `opencode service stop` ends exactly the service recorded in
/// that home's own registry; it starts none when no service runs (probed 2.11.2026). The Cockpit uses
/// it to bind a tile's service lifetime to the tile itself (review 8, point 5), never a broad process
/// pattern.
public enum OpenCodeServiceCommand {
    public static let timeout: TimeInterval = 15

    /// Blocking; call it off the main thread. True when no service is left running for this home.
    @discardableResult
    public static func stop(
        executable: URL, environment: [String: String], directory: URL,
        timeout: TimeInterval = OpenCodeServiceCommand.timeout,
    ) -> Bool {
        run("stop", executable: executable, environment: environment, directory: directory, timeout: timeout)
    }

    /// What the home's own registry says about its service.
    public enum State: Equatable, Sendable {
        case running
        /// The command answered and named no service: proven stopped.
        case stopped
        /// The command did not answer or its output is unreadable. Never a reason to touch anything.
        case unknown
    }

    /// Blocking; the home's registry read as three values. Only `.stopped` may lead to ending
    /// something; `.unknown` protects a possibly live tile (review 11, point 1).
    public static func state(
        executable: URL, environment: [String: String], directory: URL,
        timeout: TimeInterval = OpenCodeServiceCommand.timeout,
    ) -> State {
        guard let result = result(
            "status", executable: executable, environment: environment, directory: directory, timeout: timeout,
        ) else { return .unknown }
        guard result.status == 0 else { return .unknown }
        guard let text = result.text else { return .running }
        return text.contains("http://127.0.0.1:") ? .running : .stopped
    }

    /// Blocking; true unless the home's registry proved that no service runs. Reads only. Unreadable
    /// or missing output counts as running: it must never delete a live tile (review 11, point 1).
    public static func isRunning(
        executable: URL, environment: [String: String], directory: URL,
        timeout: TimeInterval = OpenCodeServiceCommand.timeout,
    ) -> Bool {
        state(executable: executable, environment: environment, directory: directory, timeout: timeout) != .stopped
    }

    private static func run(
        _ verb: String, executable: URL, environment: [String: String], directory: URL, timeout: TimeInterval,
    ) -> Bool {
        result(verb, executable: executable, environment: environment, directory: directory, timeout: timeout)?
            .status == 0
    }

    /// A one-shot read in a home that no tile shares (the lab): the CLI's managed service outlives a
    /// `session list`/`export`/`models` and is then used by nothing (3.11.2026). A service that already
    /// ran is reused and kept; a service this read started is stopped again through the same home's
    /// registry, never by a process pattern; an unreadable status reads nothing. Cockpit reads of a
    /// tile's store use `readThroughService`.
    public static func withOwnService<T>(
        executable: URL, environment: [String: String], directory: URL,
        _ body: () -> T?,
    ) -> T? {
        readThroughService(
            executable: executable, environment: environment, directory: directory, mayStartService: true, body,
        )
    }

    /// A read of a session store that live tiles may be using right now (F2, 17.11.2026). Every new
    /// OpenCode server runs `SessionRestart` over the account's shared database when it boots and
    /// interrupts the running turns, open question forms and shell calls of every tile on it. The read
    /// therefore only goes through the service this environment's registry already names (a live
    /// tile's own) and starts none unless the caller proved that no tile uses the database
    /// (`mayStartService`); such a service is stopped again right after the read. A status that could
    /// not be read reads nothing and touches nothing: the caller reads again on its next pass.
    /// Ceiling: a tile whose service ends between the status and the read starts it again.
    public static func readThroughService<T>(
        executable: URL, environment: [String: String], directory: URL, mayStartService: Bool,
        _ body: () -> T?,
    ) -> T? {
        switch state(executable: executable, environment: environment, directory: directory) {
        case .running:
            return body()
        case .stopped:
            guard mayStartService else { return nil }
            let result = body()
            stop(executable: executable, environment: environment, directory: directory)
            return result
        case .unknown:
            return nil
        }
    }

    /// The command's exit status and its readable output (nil when the bytes are not UTF-8). The status
    /// says whether the command ran; the text never decides alone. The output is drained while the
    /// command runs (`BoundedProcessRunner`), so a long answer cannot stall on the pipe.
    private static func result(
        _ verb: String, executable: URL, environment: [String: String], directory: URL, timeout: TimeInterval,
    ) -> (status: Int32, text: String?)? {
        guard let outcome = BoundedProcessRunner.run(
            executable, ["service", verb], environment: environment, directory: directory,
            deadline: Date().addingTimeInterval(timeout), commandTimeout: timeout,
        ) else { return nil }
        return (outcome.status, outcome.text)
    }
}
