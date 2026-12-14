import CoreDomain
import Foundation
import GitWorkspaceAdapter
import ProjectFeature
import ReleaseChannelFeature
import Security

/// Records one independently verified local Terminal Cockpit installation. This deliberately is not an MCP tool:
/// it has no caller-controlled bundle, revision or release target and cannot start a build, install or session.
enum ExternalInstallDeliveryCommand {
    static let name = "record-external-install"
    private static let bundle = URL(fileURLWithPath: "/Applications/Terminal Cockpit.app", isDirectory: true)
    private static let expectedBundleID = "de.exampleorg.TerminalCockpit"
    private static let expectedTeamID = "XXXXXXXXXX"
    private static let expectedRemotes: Set<String> = [
        "https://github.com/exampleorg/terminalcockpit.git",
        "https://github.com/exampleorg/terminalcockpit",
        "git@github.com:exampleorg/terminalcockpit.git",
        "ssh://git@github.com/exampleorg/terminalcockpit.git",
    ]

    static let usage = "Aufruf: record-external-install --repo <TerminalCockpit-Checkout>"

    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count == 2, arguments[0] == "--repo", arguments[1].hasPrefix("/") else {
            return fail("Ungültiger Aufruf")
        }
        do {
            let store = try ReleaseChannelStore.locate(URL(fileURLWithPath: arguments[1], isDirectory: true))
            guard isTerminalCockpitRepository(store.projectRoot) else { throw Failure.wrongRepository }
            let evidence = try installedEvidence()
            let outcome = try store.mutateIfChanged { state in
                // Verification is deliberately repeated while the state lock is held. An app replacement after
                // the first observation cannot be committed as the first app's delivery evidence.
                guard try installedEvidence() == evidence else { throw Failure.installationChanged }
                let relation = try relation(
                    of: evidence.revision,
                    to: state.candidate?.deliveredRevision,
                    root: store.projectRoot,
                )
                return try ExternalInstallDelivery.record(&state, evidence: evidence, relation: relation, now: Date())
            }
            printJSON(evidence, outcome: outcome)
            return 0
        } catch {
            return fail(error.localizedDescription)
        }
    }

    private static func installedEvidence() throws -> ExternalInstallDelivery.Evidence {
        guard let before = BundleDeliveryRevision.read(bundleURL: bundle), validIdentity(bundle),
              let build = before.build.flatMap(Int.init), let revision = before.revision,
              BundleDeliveryRevision.read(bundleURL: bundle) == before
        else { throw Failure.invalidInstallation }
        return .init(build: build, revision: revision)
    }

    /// The fixed local app is accepted only when macOS validates its strict, shipping-grade code signature against
    /// the expected identifier and Apple team. No source-checkout script participates in this trust decision.
    private static func validIdentity(_ url: URL) -> Bool {
        var requirement: SecRequirement?, code: SecStaticCode?, information: CFDictionary?
        let text = "identifier \"\(expectedBundleID)\" and anchor apple generic "
            + "and certificate leaf[subject.OU] = \"\(expectedTeamID)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(
                  code,
                  SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures),
                  requirement,
              ) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) ==
              errSecSuccess,
              let signing = information as? [String: Any],
              signing[kSecCodeInfoIdentifier as String] as? String == expectedBundleID,
              signing[kSecCodeInfoTeamIdentifier as String] as? String == expectedTeamID,
              let flags = signing[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & 0x10000 != 0,
              let certificates = signing[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first,
              let identity = SecCertificateCopySubjectSummary(leaf) as String?,
              identity.hasPrefix("Developer ID Application: "),
              identity.hasSuffix("(\(expectedTeamID))")
        else { return false }
        return true
    }

    private static func isTerminalCockpitRepository(_ root: URL) -> Bool {
        guard let remote = git(["remote", "get-url", "origin"], in: root)?.lowercased() else { return false }
        return expectedRemotes.contains(remote)
    }

    private static func relation(
        of installed: String,
        to delivered: String?,
        root: URL,
    ) throws -> ExternalInstallDelivery.Relation {
        guard isCommit(installed) else { throw Failure.invalidInstallation }
        guard gitStatus(["merge-base", "--is-ancestor", installed, "refs/remotes/origin/main"], in: root) == 0
        else { throw Failure.invalidInstallation }
        guard let delivered else {
            return .first
        }
        guard isCommit(delivered) else { throw Failure.invalidInstallation }
        if installed == delivered {
            return .same
        }
        if gitStatus(["merge-base", "--is-ancestor", delivered, installed], in: root) == 0 {
            return .newer
        }
        if gitStatus(["merge-base", "--is-ancestor", installed, delivered], in: root) == 0 {
            return .older
        }
        return .unrelated
    }

    private static func isCommit(_ value: String) -> Bool {
        value.utf8.count == 40 && value.allSatisfy(\.isHexDigit)
    }

    private static func git(_ arguments: [String], in root: URL) -> String? {
        guard let result = executeGit(arguments, in: root), result.status == 0,
              !result.stdoutTruncated,
              let output = String(bytes: result.stdout, encoding: .utf8)
        else { return nil }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func gitStatus(_ arguments: [String], in root: URL) -> Int32? {
        executeGit(arguments, in: root)?.status
    }

    private static func executeGit(_ arguments: [String], in root: URL) -> GitCommandResult? {
        try? ReleaseAsync.wait {
            try await GitProcessExecutor().execute(.init(directory: root, arguments: arguments, outputLimit: 16384))
        }
    }

    private static func printJSON(
        _ evidence: ExternalInstallDelivery.Evidence,
        outcome: ExternalInstallDelivery.Outcome,
    ) {
        let result: String
        let label: String
        switch outcome {
        case let .recorded(value): result = "recorded"; label = value
        case let .alreadyRecorded(value): result = "already-recorded"; label = value
        }
        let object: [String: Any] = [
            "build": evidence.build,
            "label": label,
            "result": result,
            "revision": evidence.revision,
        ]
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        FileHandle.standardOutput.write((data ?? Data()) + Data("\n".utf8))
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(message)\n\(usage)\n".utf8))
        return 2
    }

    private enum Failure: LocalizedError {
        case wrongRepository
        case invalidInstallation
        case installationChanged

        var errorDescription: String? {
            switch self {
            case .wrongRepository: "Kein Terminal-Cockpit-Hauptrepository."
            case .invalidInstallation: "Installierte Terminal-Cockpit-App ist nicht eindeutig signiert oder belegt."
            case .installationChanged: "Installierte Terminal-Cockpit-App änderte sich während der Prüfung."
            }
        }
    }
}
