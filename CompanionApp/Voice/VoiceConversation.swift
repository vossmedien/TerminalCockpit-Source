import AVFoundation
import CompanionAPI
import Foundation
import Observation

/// Turn-based voice conversation with the real orchestrator on the Mac: listen until a pause,
/// send the sentence as a chat message, wait for the coordinator's reply, speak it, listen again.
@MainActor
@Observable
final class VoiceConversation {
    enum Phase: Equatable {
        case idle, listening, thinking, speaking
        case failed(String)
    }

    private(set) var phase = Phase.idle
    private(set) var transcript = ""
    private(set) var reply = ""
    private(set) var level: Float = 0
    var isMuted = false

    @ObservationIgnored private let transcriber = LiveTranscriber()
    @ObservationIgnored private let speaker = CompanionSpeaker()
    @ObservationIgnored private var silenceTask: Task<Void, Never>?
    @ObservationIgnored private var replyTask: Task<Void, Never>?
    @ObservationIgnored private let sync: CompanionSync
    @ObservationIgnored private let commands: CompanionCommands
    /// A pause this long after speech ends the user's turn.
    static let endOfTurnSilence: Duration = .milliseconds(1400)
    /// The coordinator can take minutes (it answers in its own turn on the Mac).
    static let replyTimeout: TimeInterval = 300

    init(sync: CompanionSync, commands: CompanionCommands) {
        self.sync = sync
        self.commands = commands
        transcriber.onTranscript = { [weak self] text in self?.heard(text) }
        transcriber.onLevel = { [weak self] value in self?.level = value }
        speaker.onFinish = { [weak self] in Task { await self?.listen() } }
    }

    func listen() async {
        guard phase != .listening, !isMuted else { return }
        transcript = ""
        do {
            try await transcriber.start()
            phase = .listening
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Tap on the orb: interrupt speaking, or end the current turn right away.
    func tap() async {
        switch phase {
        case .speaking:
            speaker.stop()
        case .listening:
            await endTurn()
        case .idle, .failed:
            await listen()
        case .thinking:
            break
        }
    }

    func setMuted(_ muted: Bool) async {
        isMuted = muted
        if muted, phase == .listening {
            await transcriber.cancel()
            phase = .idle
        } else if !muted, phase == .idle {
            await listen()
        }
    }

    func stop() async {
        silenceTask?.cancel()
        replyTask?.cancel()
        speaker.stop()
        await transcriber.cancel()
        phase = .idle
    }

    private func heard(_ text: String) {
        transcript = text
        silenceTask?.cancel()
        guard !text.isEmpty else { return }
        silenceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.endOfTurnSilence)
            guard !Task.isCancelled else { return }
            await self?.endTurn()
        }
    }

    private func endTurn() async {
        silenceTask?.cancel()
        let text = await transcriber.finish()
        guard !text.isEmpty else {
            phase = .idle
            await listen()
            return
        }
        await send(text)
    }

    /// A sentence as if it had been spoken; used by `--voice-say` to test the conversation on a
    /// device without a microphone (e.g. under iPhone Mirroring).
    func say(_ text: String) async {
        await transcriber.cancel()
        await send(text)
    }

    private func send(_ text: String) async {
        transcript = text
        phase = .thinking
        let sentAt = Date()
        guard await commands.send(.chat, text: text) != nil else {
            phase = .failed(commands.sendError ?? String(localized: "Senden fehlgeschlagen"))
            return
        }
        replyTask = Task { [weak self] in await self?.awaitReply(after: sentAt) }
    }

    /// Polls for the coordinator's next message; the Mac mirrors chat within seconds.
    private func awaitReply(after sentAt: Date) async {
        let deadline = sentAt.addingTimeInterval(Self.replyTimeout)
        while !Task.isCancelled, Date() < deadline {
            await sync.refresh()
            if let answer = sync.sortedChat.last(where: { $0.role == .coordinator && $0.createdAt > sentAt }) {
                reply = answer.text
                phase = .speaking
                speaker.speak(Self.spoken(answer.text))
                return
            }
            try? await Task.sleep(for: .seconds(3))
        }
        if !Task.isCancelled {
            phase = .failed(String(localized: "Der Orchestrator hat noch nicht geantwortet."))
        }
    }

    /// The coordinator writes Markdown; speech gets the words without the markup.
    static func spoken(_ markdown: String) -> String {
        let plain = (try? AttributedString(
            markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace),
        )).map { String($0.characters) } ?? markdown
        return plain
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
