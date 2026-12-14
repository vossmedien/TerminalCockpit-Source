import Foundation
import Observation

/// The one place everything starts from: the recipient, the unsent words and which writing surface
/// is open. Lives in the UI; sending goes through the existing commands.
@MainActor
@Observable
final class ComposerState {
    enum Mode: Hashable {
        case message, task, capture
    }

    /// After this long the bar goes back to the orchestrator, so an old project is not written to by habit.
    static let recipientLifetime: TimeInterval = 30 * 60
    private static let recipientKey = "companion.composer.recipient"
    private static let usedAtKey = "companion.composer.recipient.usedAt"

    private(set) var recipient: CompanionRecipient
    var draft = ""
    var picture = ComposerPictureState.none
    var mode = Mode.message
    var showsSheet = false
    var showsDictation = false
    /// Chat views hold their own recipient; dictation started there cannot switch it.
    private(set) var dictationIsLocked = false
    /// The message a conversation's dictation answers; the panel sends it along like the field does.
    private(set) var dictationQuote: String?
    @ObservationIgnored private(set) var onDictationSent: (() -> Void)?
    /// A conversation keeps refused words in its own field, next to the quote they answer.
    @ObservationIgnored private(set) var onDictationKept: ((String) -> Void)?
    private var usedAt: Date?
    private let defaults: UserDefaults
    private let persists: Bool

    init(defaults: UserDefaults = .standard, persists: Bool = !CompanionRouter.isDemo, now: Date = Date()) {
        self.defaults = defaults
        self.persists = persists
        let stored = persists ? defaults.data(forKey: Self.recipientKey)
            .flatMap { try? JSONDecoder().decode(CompanionRecipient.self, from: $0) } : nil
        let used = persists ? defaults.object(forKey: Self.usedAtKey) as? Date : nil
        recipient = Self.standing(stored, usedAt: used, now: now)
        usedAt = recipient == .orchestrator ? nil : used
    }

    static func standing(_ stored: CompanionRecipient?, usedAt: Date?, now: Date) -> CompanionRecipient {
        guard let stored, let usedAt, now.timeIntervalSince(usedAt) < recipientLifetime, usedAt <= now else {
            return .orchestrator
        }
        return stored
    }

    /// The 30 minutes also pass while the app stays open.
    func refreshRecipient(now: Date = Date()) {
        recipient = Self.standing(recipient, usedAt: usedAt, now: now)
    }

    func select(_ recipient: CompanionRecipient, now: Date = Date()) {
        self.recipient = recipient
        usedAt = now
        remember()
    }

    func openSheet(_ mode: Mode = .message) {
        refreshRecipient()
        self.mode = mode
        showsSheet = true
    }

    func openDictation(
        for recipient: CompanionRecipient? = nil, quote: String? = nil, onSent: (() -> Void)? = nil,
        onKept: ((String) -> Void)? = nil,
    ) {
        if let recipient {
            select(recipient)
        } else {
            refreshRecipient()
        }
        dictationIsLocked = recipient != nil
        dictationQuote = quote
        onDictationSent = onSent
        onDictationKept = onKept
        showsDictation = true
    }

    /// Spoken words join what is already written instead of replacing it.
    func keepInDraft(_ words: String) {
        draft = [draft, words].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func didSend(to recipient: CompanionRecipient, now: Date = Date()) {
        select(recipient, now: now)
        draft = ""
        picture = .none
    }

    private func remember() {
        guard persists else { return }
        defaults.set(try? JSONEncoder().encode(recipient), forKey: Self.recipientKey)
        defaults.set(usedAt, forKey: Self.usedAtKey)
    }
}
