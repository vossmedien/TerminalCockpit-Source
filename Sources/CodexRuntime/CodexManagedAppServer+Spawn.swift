import Foundation

public typealias CodexLocalSpawnCallbacks = (
    begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void,
)
public typealias CodexLocalSpawnCallbackProvider = @Sendable (String) async throws -> CodexLocalSpawnCallbacks

extension CodexManagedAppServer {
    func launch() async throws -> CodexManagedServerEndpoint {
        guard !localSpawnOutcomeUnconfirmed else { throw CodexManagedServerError.startUnconfirmed }
        guard let localSpawnCallbacks else { throw CodexManagedServerError.unavailable }
        let expected = generation
        try profile.prepare()
        let identity = try CodexExecutableIdentity.capture(executableURL)
        let files = try CodexManagedServerFiles()
        self.files = files
        let process = Process()
        self.process = process
        process.executableURL = executableURL
        process.arguments = ["app-server"] + profile.arguments + [
            "--listen", "ws://127.0.0.1:0",
            "--ws-auth", "capability-token", "--ws-token-file", files.tokenURL.path,
        ]
        process.environment = try profile.appServerEnvironment(
            executable: executableURL, privateDirectory: files.directory,
        )
        process.currentDirectoryURL = profile.homeDirectory
        process.standardInput = FileHandle.nullDevice
        let output = CodexManagedServerOutput()
        self.output = output
        process.standardOutput = FileHandle.nullDevice
        process.standardError = output.pipe
        output.start()
        defer { output.closeWriter() }
        try identity.validate(executableURL)
        // Preparation errors cannot strand a reservation. Waiting/unknown begin retains this attempt.
        localSpawnPending = true
        let callbacks = try await localSpawnCallbacks("\(localRuntimeIdentifier)/\(localSpawnAttempt)")
        try Task.checkCancellation()
        guard generation == expected, stopTask == nil, self.process === process else { throw CancellationError() }
        try identity.validate(executableURL)
        try startAdmittedProcess(process, callbacks: callbacks)
        return try await awaitAnnouncement(files: files, process: process)
    }

    private func startAdmittedProcess(_ process: Process, callbacks: CodexLocalSpawnCallbacks) throws {
        // The existing host reservation's synchronous ACK is the final operation before run.
        // Waiting/unknown must return through the same provider and binding, never finish blindly.
        try callbacks.begin()
        do {
            try process.run()
        } catch {
            // run threw: no child was created. A missing finish ACK still propagates as unknown.
            try finishAdmittedStart(callbacks)
            throw error
        }
        processIdentity = CodexManagedProcessIdentity.capture(process.processIdentifier)
        guard processIdentity != nil else {
            // No suspension since run(): this Process still owns this newly spawned child.
            if process.isRunning {
                process.terminate()
            }
            try finishAdmittedStart(callbacks)
            throw CodexManagedServerError.unavailable
        }
        // Capture ownership first: if finish loses its transport, endpoint cleanup can stop our child.
        try finishAdmittedStart(callbacks)
    }

    private func finishAdmittedStart(_ callbacks: CodexLocalSpawnCallbacks) throws {
        do {
            try callbacks.finish()
            localSpawnPending = false
            localSpawnAttempt += 1
        } catch {
            // Cleanup may end our child, but cannot invent a finish ACK for the original reservation.
            localSpawnOutcomeUnconfirmed = true
            throw error
        }
    }

    func awaitAnnouncement(
        files: CodexManagedServerFiles,
        process: Process,
    ) async throws -> CodexManagedServerEndpoint {
        for _ in 0 ..< 100 {
            try Task.checkCancellation()
            guard process.isRunning else { throw CodexManagedServerError.unavailable }
            if let endpoint = try files.endpoint(
                announcement: output?.captured ?? Data(),
                runtimeIdentifier: localRuntimeIdentifier,
            ) {
                return endpoint
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CodexManagedServerError.invalidAnnouncement
    }
}
