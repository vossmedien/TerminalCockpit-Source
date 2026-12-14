import CoreDomain
import Foundation
import OpenCodeAdapter

/// The running device logins of the OpenCode accounts, one per account. Each attempt owns its own
/// CLI task: a challenge reaches only its own attempt, the approval page opens once, and cancel or
/// the deadline end exactly that task's process (ADR 0039, Nachtrag 3.11.2026).
@MainActor
final class OpenCodeLoginAttempts {
    typealias Login = @Sendable (
        AccountID, URL, @escaping @Sendable (OpenCodeDeviceChallenge) -> Void,
    ) async -> Bool

    private struct Attempt {
        let token = UUID()
        var task: Task<Bool, Never>?
        var openedBrowser = false
        var ending: String?
    }

    private var attempts: [AccountID: Attempt] = [:]
    private let login: Login
    private let openURL: @MainActor (URL) -> Void
    private let deadline: Duration

    init(login: @escaping Login, open: @escaping @MainActor (URL) -> Void, deadline: Duration) {
        self.login = login
        openURL = open
        self.deadline = deadline
    }

    /// Runs one login of `id` in `home`. `present` gets the challenge on the main actor; `waiting`
    /// runs while the CLI waits for the approval (the row's own checks). Returns whether the CLI
    /// approved and, for a cancel or the deadline, why it ended.
    func run(
        _ id: AccountID, home: URL, present: @escaping @MainActor (OpenCodeDeviceChallenge) -> Void,
        waiting: () async -> Void,
    ) async -> (approved: Bool, ending: String?) {
        let attempt = Attempt()
        let token = attempt.token
        attempts[id] = attempt
        let login = login
        let task = Task {
            await login(id, home) { value in
                Task { @MainActor in self.deliver(value, for: id, token: token, to: present) }
            }
        }
        attempts[id]?.task = task
        let timer = Task {
            try? await Task.sleep(for: deadline)
            guard !Task.isCancelled, attempts[id]?.token == token else { return }
            end(id, because: String(
                localized: "Die Anmeldung wurde nach 15 Minuten ohne Freigabe beendet.", bundle: .main,
            ))
        }
        await waiting()
        let approved = await task.value
        timer.cancel()
        let ending = attempts[id]?.ending
        attempts[id] = nil
        return (approved, ending)
    }

    func cancel(_ id: AccountID) {
        end(id, because: String(localized: "Die Anmeldung wurde abgebrochen.", bundle: .main))
    }

    private func end(_ id: AccountID, because reason: String) {
        guard let task = attempts[id]?.task else { return }
        attempts[id]?.ending = reason
        task.cancel()
    }

    /// A late challenge of an ended or replaced attempt is dropped; only `https` on opencode.ai opens.
    private func deliver(
        _ value: OpenCodeDeviceChallenge, for id: AccountID, token: UUID,
        to present: @MainActor (OpenCodeDeviceChallenge) -> Void,
    ) {
        guard attempts[id]?.token == token else { return }
        present(value)
        guard attempts[id]?.openedBrowser == false, Self.opensInBrowser(value.verificationURL) else { return }
        attempts[id]?.openedBrowser = true
        openURL(value.verificationURL)
    }

    static func opensInBrowser(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "opencode.ai" || host.hasSuffix(".opencode.ai")
    }

    static func outcome(_ result: (approved: Bool, ending: String?), authenticated: Bool) -> String {
        if result.approved || authenticated {
            return String(localized: "OpenCode-Konto ist angemeldet.", bundle: .main)
        }
        return result.ending ?? String(
            localized: "Die Anmeldung wurde nicht abgeschlossen; Go-Modelle bleiben ohne Login gesperrt.",
            bundle: .main,
        )
    }
}
