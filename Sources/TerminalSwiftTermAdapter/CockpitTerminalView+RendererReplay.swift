import AppKit

extension CockpitTerminalView {
    /// Rebuilds the visible terminal from the bytes of the still attached PTY. This never sends
    /// input or changes the process; a retained-host refresh first proves that exact PTY still
    /// exists, then uses this bounded trace (or host `reopen` when `outputTrace` was released).
    func reloadRendererFromRecordedOutput() {
        rendererNeedsFullReplay = true
        rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
        guard isRendererActive else { return }
        beginRendererReplay()
        needsDisplay = true
    }

    func appendRendererReplayCatchUp(_ slice: ArraySlice<UInt8>) {
        guard !slice.isEmpty else { return }
        if let skipUntil = replaySkipUntilOffset, let stream = hostStream {
            let endOffset = stream.deliveredOffset
            let startOffset = endOffset >= UInt64(slice.count) ? endOffset - UInt64(slice.count) : 0
            if endOffset <= skipUntil {
                return
            }
            if startOffset < skipUntil {
                let trimmed = slice.dropFirst(Int(skipUntil - startOffset))
                if !trimmed.isEmpty {
                    rendererReplayCatchUp.append(trimmed)
                }
                return
            }
        }
        rendererReplayCatchUp.append(slice)
    }

    /// An intact renderer needs only output missed while hidden. A tile being shown (`hydrating`)
    /// rebuilds from the headless state where it can (TC#83).
    func beginRendererReplay(hydrating: Bool = false) {
        cancelRendererReplay()
        let rebuild = rendererNeedsFullReplay || rendererPendingOutput.didDiscardBytes
        if rebuild, hydrating, hydrateRendererFromHeadless() {
            rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
            rendererNeedsFullReplay = false
            noteRendererRebuild(.hydrated)
            activateMetalRenderer()
            noteRendererRevealComplete()
            return
        }
        if rebuild, isOutputTraceReleased || isOutputTraceTruncated {
            beginHostedReplayFromHost()
            return
        }
        let replay = rebuild ? outputTrace.bytes : rendererPendingOutput.bytes
        rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
        rendererNeedsFullReplay = false
        if rebuild {
            noteRendererRebuild(.replayed)
        } else if !replay.isEmpty {
            rendererReveal?.path = .caughtUp
        }
        startRendererReplay(replay, resetTerminal: rebuild)
    }

    private func startRendererReplay(_ replay: [UInt8], resetTerminal: Bool) {
        guard !replay.isEmpty else {
            activateMetalRenderer()
            noteRendererRevealComplete()
            return
        }
        isRendererReplayInProgress = true
        showRendererReplayOverlay()
        disableMetalRenderer()
        if resetTerminal {
            terminal.resetToInitialState()
        }
        rendererReplayCatchUp = BoundedTerminalTrace(capacity: outputTrace.capacity)
        rendererReplayGeneration += 1
        let generation = rendererReplayGeneration
        rendererReplayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard await feedRendererReplay(replay, generation: generation) else { return }
            await drainRendererReplayCatchUp(generation: generation)
        }
    }

    private func beginHostedReplayFromHost() {
        rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
        rendererNeedsFullReplay = false
        guard let stream = hostStream, stream.canReconnectLocally, stream.isRunning else {
            if hydrateRendererFromHeadless(allowFallbackWhenReleased: true) {
                noteRendererRebuild(.hydrated)
            }
            isOutputTraceReleased = false
            activateMetalRenderer()
            noteRendererRevealComplete()
            return
        }
        noteRendererRebuild(.replayed)
        isRendererReplayInProgress = true
        showRendererReplayOverlay()
        disableMetalRenderer()
        rendererReplayCatchUp = BoundedTerminalTrace(capacity: outputTrace.capacity)
        let replayStartOffset = stream.deliveredOffset
        replaySkipUntilOffset = replayStartOffset
        rendererReplayGeneration += 1
        let generation = rendererReplayGeneration
        rendererReplayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await runHostedReplayFromHost(stream: stream, replayStartOffset: replayStartOffset, generation: generation)
        }
    }

    private func runHostedReplayFromHost(
        stream: HostStream, replayStartOffset: UInt64, generation: Int,
    ) async {
        do {
            let (reopenOffset, fetched) = try await stream.fetchReplayOffMainActor()
            guard rendererReplayIsCurrent(generation), hostStream === stream else { return }
            let replay = synchronizeHostedReplay(
                fetched, reopenOffset: reopenOffset,
                replayStartOffset: replayStartOffset, currentDeliveredOffset: stream.deliveredOffset,
            )
            var restoredTrace = TerminalReplayTrace(capacity: outputTrace.capacity)
            restoredTrace.append(replay[...])
            outputTrace = restoredTrace
            isOutputTraceTruncated = false
            isOutputTraceReleased = false
            terminal.resetToInitialState()
            guard await feedRendererReplay(replay, generation: generation) else { return }
            await drainRendererReplayCatchUp(generation: generation)
        } catch {
            guard rendererReplayIsCurrent(generation) else { return }
            _ = hydrateRendererFromHeadless(allowFallbackWhenReleased: true)
            finishRendererReplay()
        }
    }

    func synchronizeHostedReplay(
        _ fetched: [UInt8], reopenOffset: UInt64, replayStartOffset: UInt64, currentDeliveredOffset: UInt64,
    ) -> [UInt8] {
        guard reopenOffset >= replayStartOffset else {
            return fetched
        }
        let overlap = reopenOffset - replayStartOffset
        if overlap <= UInt64(fetched.count) {
            return Array(fetched.dropLast(Int(overlap)))
        }
        replaySkipUntilOffset = reopenOffset
        if currentDeliveredOffset <= reopenOffset {
            rendererReplayCatchUp = BoundedTerminalTrace(capacity: outputTrace.capacity)
        } else {
            let delta = currentDeliveredOffset - reopenOffset
            let keepCount = delta <= UInt64(Int.max) ? Int(delta) : Int.max
            let tail = keepCount <= rendererReplayCatchUp.count ? Array(rendererReplayCatchUp.bytes.suffix(keepCount))
                : []
            rendererReplayCatchUp = BoundedTerminalTrace(capacity: outputTrace.capacity)
            if !tail.isEmpty {
                rendererReplayCatchUp.append(tail[...])
            }
        }
        return fetched
    }

    func feedRendererReplay(_ bytes: [UInt8], generation: Int) async -> Bool {
        var offset = 0
        while offset < bytes.count {
            guard rendererReplayIsCurrent(generation) else { return false }
            let end = min(offset + Self.replayChunkSize, bytes.count)
            isFeedingReplay = true
            feed(byteArray: bytes[offset ..< end])
            isFeedingReplay = false
            offset = end
            if offset < bytes.count {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        return rendererReplayIsCurrent(generation)
    }

    func drainRendererReplayCatchUp(generation: Int) async {
        while rendererReplayIsCurrent(generation) {
            if rendererReplayCatchUp.didDiscardBytes {
                if isOutputTraceReleased {
                    beginHostedReplayFromHost()
                    return
                }
                showRendererReplayOverlay()
                terminal.resetToInitialState()
                rendererReplayCatchUp = BoundedTerminalTrace(capacity: outputTrace.capacity)
                let latestReplay = outputTrace.bytes
                guard await feedRendererReplay(latestReplay, generation: generation) else { return }
                continue
            }

            let catchUp = rendererReplayCatchUp.bytes
            if catchUp.isEmpty {
                finishRendererReplay()
                return
            }

            rendererReplayCatchUp = BoundedTerminalTrace(capacity: outputTrace.capacity)
            guard await feedRendererReplay(catchUp, generation: generation) else { return }
        }
    }

    private func finishRendererReplay() {
        isOutputTraceReleased = false
        replaySkipUntilOffset = nil
        isRendererReplayInProgress = false
        rendererReplayTask = nil
        removeRendererReplayOverlay()
        activateMetalRenderer()
        needsDisplay = true
        noteRendererRevealComplete()
    }

    func rendererReplayIsCurrent(_ generation: Int) -> Bool {
        !Task.isCancelled
            && isRendererActive
            && isRendererReplayInProgress
            && rendererReplayGeneration == generation
    }

    func cancelRendererReplay() {
        rendererReplayTask?.cancel()
        rendererReplayTask = nil
        rendererReplayGeneration += 1
        replaySkipUntilOffset = nil
        isRendererReplayInProgress = false
        removeRendererReplayOverlay()
        rendererReplayCatchUp = BoundedTerminalTrace(capacity: outputTrace.capacity)
    }
}
