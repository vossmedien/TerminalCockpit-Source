import CodexAppServerProtocol
import Darwin
import Foundation

final class TerminationDrainReadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var generationValue = 0
    private var unconsumedReadCount = 0

    func record() {
        lock.lock()
        generationValue &+= 1
        unconsumedReadCount &+= 1
        lock.unlock()
    }

    func consumed() {
        lock.lock()
        precondition(unconsumedReadCount > 0, "Consumed output read without a matching record")
        unconsumedReadCount -= 1
        lock.unlock()
    }

    func snapshot() -> (generation: Int, hasUnconsumedRead: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (generationValue, unconsumedReadCount > 0)
    }
}

extension CodexAppServerClient {
    /// A new history reader is distinct from a full-stop receipt or permission to replay work.
    public var canReconnectReadOnlyHelper: Bool {
        processWasLaunched && !process.isRunning && initialization != nil && onlyReadOnlyRequests
            && launchedProcessTree?.hasEnded == true
    }

    func bindLaunchedProcessTree(before method: String, params: JSONValue? = nil) {
        let readOnly = ["thread/list", "thread/read"].contains(method)
            || method == "account/read" && params?.objectValue?["refreshToken"] == .bool(false)
        onlyReadOnlyRequests = onlyReadOnlyRequests && readOnly
        guard ["thread/start", "thread/resume", "thread/fork"].contains(method) else { return }
        launchedProcessTree = launchedProcessTree?.includingCurrentDescendants()
    }

    static var terminationDrainInactivityDuration: Duration {
        .seconds(2)
    }

    func timeoutRequest(id: Int) {
        guard let request = pending.removeValue(forKey: id) else { return }
        inputWriter?.cancel(requestID: id, error: CodexAppServerError.requestTimedOut(method: request.method))
        request.response.resolve(.failure(CodexAppServerError.requestTimedOut(method: request.method)))
    }

    func cancelRequest(id: Int, method: String) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        inputWriter?.cancel(requestID: id, error: CodexAppServerError.requestCancelled(method: method))
        request.response.resolve(.failure(CodexAppServerError.requestCancelled(method: method)))
    }

    func processTerminated(status: Int32) async {
        guard terminalFailure == nil else { return }
        if outputDidReachEOF {
            await invalidateTransport(with: .transportClosed(status))
            return
        }
        terminatedProcessStatus = status
        scheduleTerminationDrainWatchdog(status: status)
    }

    func scheduleTerminationDrainWatchdog(status: Int32) {
        terminationDrainTask?.cancel()
        let expectedGeneration = terminationDrainGeneration
        let expectedReadGeneration = terminationDrainReadProgress.snapshot().generation
        terminationDrainTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.terminationDrainInactivityDuration)
            } catch {
                return
            }
            await self?.finishAfterTermination(
                status: status,
                expectedGeneration: expectedGeneration,
                expectedReadGeneration: expectedReadGeneration,
            )
        }
    }

    func recordTerminationDrainProgress() {
        terminationDrainGeneration &+= 1
        if let status = terminatedProcessStatus {
            scheduleTerminationDrainWatchdog(status: status)
        }
    }

    func outputReachedEOF() async {
        terminationDrainTask?.cancel()
        terminationDrainTask = nil
        outputDidReachEOF = true
        outputReadTask?.cancel()
        outputReadTask = nil
        shutdownRemoteTransport()
        if let failure = accumulatorCompletionFailure() {
            await invalidateTransport(with: failure)
            return
        }
        guard terminalFailure == nil, !stopping else { return }
        if let status = knownTerminationStatus ?? terminatedProcessStatus {
            await invalidateTransport(with: .transportClosed(status))
        } else {
            scheduleEOFProcessStatusWatchdog()
        }
    }

    func scheduleEOFProcessStatusWatchdog() {
        terminationDrainTask?.cancel()
        terminationDrainTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.terminationDrainInactivityDuration)
            } catch {
                return
            }
            await self?.finishAfterEOFProcessStatusWait()
        }
    }

    func finishAfterEOFProcessStatusWait() async {
        guard terminalFailure == nil, !stopping, outputDidReachEOF else { return }
        await invalidateTransport(with: .transportClosed(knownTerminationStatus))
    }

    func finishAfterTermination(
        status: Int32,
        expectedGeneration: Int,
        expectedReadGeneration: Int,
    ) async {
        guard terminalFailure == nil,
              !stopping,
              terminatedProcessStatus == status,
              terminationDrainGeneration == expectedGeneration
        else {
            return
        }
        let readProgress = terminationDrainReadProgress.snapshot()
        guard readProgress.generation == expectedReadGeneration,
              !readProgress.hasUnconsumedRead
        else {
            // A pipe callback observed bytes before its actor hop could update the
            // accumulator, or the actor is still consuming a completed read. Start
            // a fresh inactivity window rather than truncating received bytes.
            scheduleTerminationDrainWatchdog(status: status)
            return
        }
        outputReadTask?.cancel()
        outputReadTask = nil
        if let failure = accumulatorCompletionFailure() {
            await invalidateTransport(with: failure)
        } else {
            await invalidateTransport(with: .transportClosed(status))
        }
    }

    func accumulatorCompletionFailure() -> CodexAppServerError? {
        do {
            try accumulator.finish()
            return nil
        } catch let error as LineAccumulatorError {
            return switch error {
            case let .frameTooLarge(maximumBytes, observedBytes):
                .frameTooLarge(maximumBytes: maximumBytes, observedBytes: observedBytes)
            case let .incompleteFrame(byteCount):
                .incompleteMessage(byteCount: byteCount)
            }
        } catch {
            return .invalidMessage(error.localizedDescription)
        }
    }

    var knownTerminationStatus: Int32? {
        processWasLaunched && !process.isRunning ? process.terminationStatus : nil
    }

    func invalidateTransport(with error: CodexAppServerError) async {
        guard terminalFailure == nil else { return }
        terminalFailure = error
        initialized = false
        terminationDrainTask?.cancel()
        terminationDrainTask = nil
        terminatedProcessStatus = nil
        outputDidReachEOF = false
        outputReadTask?.cancel()
        outputReadTask = nil
        failPending(with: error)
        await notificationInbox.resolveAll(with: false)
        _ = await stop()
    }

    func failPending(with error: any Error) {
        let requests = pending.values
        pending.removeAll()
        for request in requests {
            request.timeout.cancel()
            request.response.resolve(.failure(error))
        }
    }
}

struct AppServerProcessIdentity: Equatable, Sendable {
    let processIdentifier: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let executablePath: String

    static func capture(_ processIdentifier: Int32) -> Self? {
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(
            processIdentifier,
            PROC_PIDTBSDINFO,
            0,
            &info,
            expectedSize,
        ) == expectedSize else {
            return nil
        }
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(processIdentifier, &pathBuffer, UInt32(pathBuffer.count)) > 0 else {
            return nil
        }
        let pathBytes = pathBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        guard let executablePath = String(bytes: pathBytes, encoding: .utf8), !executablePath.isEmpty else {
            return nil
        }
        return Self(
            processIdentifier: processIdentifier,
            startSeconds: info.pbi_start_tvsec,
            startMicroseconds: info.pbi_start_tvusec,
            executablePath: executablePath,
        )
    }
}
