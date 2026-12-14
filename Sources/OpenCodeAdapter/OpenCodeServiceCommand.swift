import Foundation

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

    public static func withOwnService<T>(
        executable: URL, environment: [String: String], directory: URL,
        _ body: () -> T?,
    ) -> T? {
        readThroughService(
            executable: executable, environment: environment, directory: directory, mayStartService: true, body,
        )
    }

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
