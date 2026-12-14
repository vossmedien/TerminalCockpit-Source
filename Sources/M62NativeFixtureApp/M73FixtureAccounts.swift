import AccountFeature
import CodexAPI
import CoreDomain
import Foundation

actor FixtureAccountRuntimeManager: AccountRuntimeManaging {
    private var profiles: [ManagedAccountProfile]

    init(supportURL: URL) {
        profiles = FixtureIdentity.all.map { identity in
            ManagedAccountProfile(
                id: identity.id,
                alias: identity.alias,
                location: AccountProfileLocation(
                    root: supportURL.appending(path: identity.rootName, directoryHint: .isDirectory),
                    codexHome: supportURL.appending(
                        path: "\(identity.rootName)/home",
                        directoryHint: .isDirectory,
                    ),
                    logs: supportURL.appending(
                        path: "\(identity.rootName)/logs",
                        directoryHint: .isDirectory,
                    ),
                ),
                status: .signedIn(CodexAccountIdentity(
                    authenticationType: "fixture",
                    email: nil,
                    plan: "Lokales Testprofil",
                )),
            )
        }
    }

    func bootstrap() {}

    func accounts() -> [ManagedAccountProfile] {
        profiles
    }

    func addAccount(alias _: String) throws -> ManagedAccountProfile {
        throw FixtureAccountError.readOnly
    }

    func renameAccount(id _: AccountID, alias _: String) throws {
        throw FixtureAccountError.readOnly
    }

    func removeAccount(id _: AccountID) throws {
        throw FixtureAccountError.readOnly
    }

    func refreshStatus(id: AccountID) -> CodexAccountStatus {
        profiles.first(where: { $0.id == id })?.status
            ?? .unavailable(message: "Testprofil nicht gefunden.")
    }

    func startBrowserLogin(id _: AccountID) throws -> CodexAccountLoginChallenge {
        throw FixtureAccountError.readOnly
    }

    func startDeviceCodeLogin(id _: AccountID) throws -> CodexAccountLoginChallenge {
        throw FixtureAccountError.readOnly
    }

    func waitForLogin(id _: AccountID, loginID _: String) -> CodexAccountLoginCompletion {
        .failed(message: FixtureAccountError.readOnly.localizedDescription)
    }

    func cancelLogin(id _: AccountID, loginID _: String) throws {
        throw FixtureAccountError.readOnly
    }

    func logout(id _: AccountID) throws {
        throw FixtureAccountError.readOnly
    }

    func runSystemCheck(id: AccountID) async throws -> CodexDoctorReport {
        guard profiles.contains(where: { $0.id == id }) else {
            throw CodexDoctorFailure.profileUnavailable
        }
        return CodexDoctorReport(
            schemaVersion: 1,
            generatedAt: "fixture",
            overallStatus: .warning,
            codexVersion: "fixture",
            processExitStatus: 0,
            fetchedAt: Date(timeIntervalSince1970: 0),
            checks: [
                CodexDoctorCheck(
                    id: "fixture.runtime",
                    category: "runtime",
                    status: .warning,
                    summary: "Lokaler Accessibility-Teststand ohne externen Codex-Systemcheck.",
                    remediation: nil,
                    durationMilliseconds: 0,
                ),
            ],
        )
    }
}

private enum FixtureAccountError: LocalizedError {
    case readOnly

    var errorDescription: String? {
        "Der lokale Accessibility-Teststand verändert keine Accounts."
    }
}
