import Foundation

extension VoiceConversationController {
    func prepareInputStream() {
        let pair = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(30))
        inputContinuation = pair.continuation
        inputStream = pair.stream
        audioTask = Task { [weak self] in
            for await data in pair.stream {
                guard let self, !Task.isCancelled else { return }
                do { try await transport.sendAudio(data) }
                catch {
                    await stop(reason: VoiceConversationFailure.connectionLost.localizedDescription)
                    return
                }
            }
        }
    }

    func capture(_ data: Data, level: Float) {
        guard sessionID != nil, phase != .closing else { return }
        self.level = isMuted ? 0 : level
        if !isMuted, level > VoiceLevel.activity {
            lastActivity = Date()
        }
        if awaitingVoiceResponse {
            updatePhase()
        }
        // GPT-Live handles spoken interruptions in its continuous duplex stream. Microphone
        // energy also includes breathing/residual echo: it must never discard output packets.
        if case .dropped = inputContinuation?.yield(data) {
            Task { await stop(reason: "Die Verbindung ist zu langsam für Audio. Bitte das Gespräch neu verbinden.") }
        }
    }

    func startIdleWatch() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            // Abfrageschleife: 5-s-Prüfung auf 90 s Stille, nur während eines Gesprächs; endet mit dem Stopp, ohne Gespräch keine Kosten.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                if sessionID != nil, !playbackActive, pendingCount == 0,
                   Date().timeIntervalSince(lastActivity) > 90 {
                    await stop(
                        reason: "Gespräch nach längerer Stille beendet. "
                            + "Mit Fortsetzen geht es im selben Kontext weiter.",
                    )
                    return
                }
            }
        }
    }
}
