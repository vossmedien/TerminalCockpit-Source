import AccountFeature
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import Observation
import ReleaseChannelFeature

struct ActiveAccountLogin: Equatable, Identifiable {
    let accountID: AccountID
    let alias: String
    let challenge: CodexAccountLoginChallenge

    var id: String {
        challenge.loginID
    }
}

struct ActiveAccountSystemCheck: Equatable {
    enum State: Equatable {
        case failed(String)
        case ready(CodexDoctorReport)
        case readyToStart
        case running
    }

    let runID: UUID
    let accountID: AccountID
    let alias: String
    var state: State
}

@MainActor
@Observable
final class AccountManagementController {
    let manager: (any AccountRuntimeManaging)?
    private var didBootstrap = false
    private var loginTask: Task<Void, Never>?
    private var systemCheckTask: Task<Void, Never>?
    private(set) var accounts: [ManagedAccountProfile] = []
    private(set) var activeLogin: ActiveAccountLogin?
    private(set) var activeSystemCheck: ActiveAccountSystemCheck?
    private(set) var isWorking = false
    /// The last action's outcome for the window's banner, with its time; a failure sets `noticeFailed`
    /// right after the text.
    var notice: String? {
        didSet {
            noticeAt = Date()
            noticeFailed = false
        }
    }

    private(set) var noticeAt = Date()
    var noticeFailed = false

    init(manager: (any AccountRuntimeManaging)?) {
        self.manager = manager
    }

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        await manager?.bootstrap()
        await reload()
    }

    func add(alias: String) async -> Bool {
        let normalizedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedAlias.isEmpty else { return false }
        var added: AccountID?
        let succeeded = await perform {
            guard let manager else { throw AccountUIError.unavailable }
            added = try await manager.addAccount(alias: normalizedAlias).id
            notice = String(
                localized: "Accountprofil wurde isoliert angelegt; Anmeldung im Browser folgt.",
                bundle: .main,
            )
        }
        // "Hinzufügen und anmelden": the sign-in follows at once; its end reports in the same banner.
        if let added {
            await startBrowserLogin(id: added)
        }
        return succeeded
    }

    func connectExistingLocal() async -> Bool {
        await perform {
            guard let manager else { throw AccountUIError.unavailable }
            _ = try await manager.connectExistingLocalAccount(alias: "Codex lokal")
            notice = String(localized: "Das bestehende lokale Codex-Home wurde verbunden.", bundle: .main)
        }
    }

    func rename(id: AccountID, alias: String) async -> Bool {
        await perform {
            guard let manager else { throw AccountUIError.unavailable }
            try await manager.renameAccount(id: id, alias: alias)
            notice = "Alias wurde aktualisiert."
        }
    }

    func addDeepSeek(alias: String, apiKey: String) async -> Bool {
        await perform {
            guard let manager else { throw AccountUIError.unavailable }
            _ = try await manager.addDeepSeekAccount(alias: alias, apiKey: apiKey)
            notice = String(localized: "DeepSeek-Profil wurde isoliert angelegt.", bundle: .main)
        }
    }

    func remove(id: AccountID) async {
        _ = await perform {
            guard let manager else { throw AccountUIError.unavailable }
            let existingLocal = accounts.first(where: { $0.id == id })?.homeKind == .existingLocal
            try await manager.removeAccount(id: id)
            notice = existingLocal
                ? String(localized: "Die Verbindung zum lokalen Codex-Home wurde entfernt.", bundle: .main)
                : String(localized: "Accountprofil wurde in den Papierkorb verschoben.", bundle: .main)
        }
    }

    /// "Status prüfen" of one profile; its card shows the progress, not the window-wide overlay.
    func checkStatus(id: AccountID) async -> ManagedAccountProfile? {
        guard let manager else { return nil }
        _ = await manager.refreshStatus(id: id)
        await reload()
        return accounts.first { $0.id == id }
    }

    func startBrowserLogin(id: AccountID) async {
        await startLogin(id: id) { manager in
            try await manager.startBrowserLogin(id: id)
        }
    }

    func startDeviceCodeLogin(id: AccountID) async {
        await startLogin(id: id) { manager in
            try await manager.startDeviceCodeLogin(id: id)
        }
    }

    func cancelLogin() async {
        guard let activeLogin, let manager else { return }
        loginTask?.cancel()
        loginTask = nil
        try? await manager.cancelLogin(id: activeLogin.accountID, loginID: activeLogin.challenge.loginID)
        self.activeLogin = nil
        notice = String(localized: "Anmeldung wurde abgebrochen.", bundle: .main)
    }

    func logout(id: AccountID) async {
        _ = await perform {
            guard let manager else { throw AccountUIError.unavailable }
            try await manager.logout(id: id)
            notice = String(localized: "Account wurde aus diesem Profil abgemeldet.", bundle: .main)
        }
    }

    func presentSystemCheck(id: AccountID) {
        guard let account = accounts.first(where: { $0.id == id }) else {
            notice = String(localized: "Das ausgewählte Accountprofil ist nicht verfügbar.", bundle: .main)
            noticeFailed = true
            return
        }
        systemCheckTask?.cancel()
        activeSystemCheck = ActiveAccountSystemCheck(
            runID: UUID(),
            accountID: id,
            alias: account.alias,
            state: .readyToStart,
        )
    }

    func startSystemCheck() {
        guard let manager, var activeSystemCheck else {
            notice = String(localized: "Das ausgewählte Accountprofil ist nicht verfügbar.", bundle: .main)
            noticeFailed = true
            return
        }
        systemCheckTask?.cancel()
        let runID = UUID()
        activeSystemCheck = ActiveAccountSystemCheck(
            runID: runID,
            accountID: activeSystemCheck.accountID,
            alias: activeSystemCheck.alias,
            state: .running,
        )
        self.activeSystemCheck = activeSystemCheck
        let id = activeSystemCheck.accountID
        systemCheckTask = Task { [weak self] in
            do {
                let report = try await manager.runSystemCheck(id: id)
                try Task.checkCancellation()
                self?.finishSystemCheck(report, runID: runID)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.failSystemCheck(error, runID: runID)
            }
        }
    }

    func dismissSystemCheck() {
        systemCheckTask?.cancel()
        systemCheckTask = nil
        activeSystemCheck = nil
    }
}

private extension AccountManagementController {
    func startLogin(
        id: AccountID,
        operation: (any AccountRuntimeManaging) async throws -> CodexAccountLoginChallenge,
    ) async {
        guard let manager, let account = accounts.first(where: { $0.id == id }) else { return }
        isWorking = true
        do {
            let challenge = try await operation(manager)
            activeLogin = ActiveAccountLogin(accountID: id, alias: account.alias, challenge: challenge)
            waitForLogin(activeLogin: activeLogin, manager: manager)
        } catch {
            notice = error.localizedDescription
            noticeFailed = true
        }
        isWorking = false
    }

    func waitForLogin(activeLogin: ActiveAccountLogin?, manager: any AccountRuntimeManaging) {
        guard let activeLogin else { return }
        loginTask?.cancel()
        loginTask = Task { [weak self] in
            let result = await manager.waitForLogin(
                id: activeLogin.accountID,
                loginID: activeLogin.challenge.loginID,
            )
            guard !Task.isCancelled else { return }
            await self?.finishLogin(result)
        }
    }

    func finishLogin(_ result: CodexAccountLoginCompletion) async {
        switch result {
        case .succeeded:
            notice = String(localized: "Anmeldung erfolgreich.", bundle: .main)
            activeLogin = nil
        case let .failed(message):
            notice = String(localized: "Anmeldung fehlgeschlagen: \(message)", bundle: .main)
            noticeFailed = true
        case .timedOut:
            notice = String(localized: "Die Anmeldung ist abgelaufen. Bitte erneut starten.", bundle: .main)
            noticeFailed = true
        }
        await reload()
    }

    func reload() async {
        accounts = await manager?.accounts() ?? []
    }

    func finishSystemCheck(_ report: CodexDoctorReport, runID: UUID) {
        guard var activeSystemCheck, activeSystemCheck.runID == runID else { return }
        activeSystemCheck.state = .ready(report)
        self.activeSystemCheck = activeSystemCheck
        systemCheckTask = nil
    }

    func failSystemCheck(_ error: Error, runID: UUID) {
        guard var activeSystemCheck, activeSystemCheck.runID == runID else { return }
        let message = (error as? CodexDoctorFailure)?.localizedDescription
            ?? String(localized: "Der Codex-Systemcheck ist momentan nicht verfügbar.", bundle: .main)
        activeSystemCheck.state = .failed(message)
        self.activeSystemCheck = activeSystemCheck
        systemCheckTask = nil
    }
}

enum AccountUIError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        String(localized: "Accountverwaltung ist ohne verfügbare Codex-CLI nicht möglich.", bundle: .main)
    }
}

extension AccountManagementController {
    func perform(_ operation: () async throws -> Void) async -> Bool {
        isWorking = true
        defer { isWorking = false }
        do {
            try await operation()
            await reload()
            return true
        } catch {
            notice = error.localizedDescription
            noticeFailed = true
            return false
        }
    }
}
