import CoreDomain
import CryptoKit
import Foundation
import os
import RemoteSessionHostAdapter
import SessionFeature

/// The CLI a tile runs. A recorded tile resumes on its site only with the CLI it was recorded with
/// (`RemoteSessionService.resume`); a Codex target always runs on this Mac.
enum RuntimeHandoffHostCLI: Sendable {
    case claude, openCode

    var runtimeProvider: RuntimeProviderID {
        switch self {
        case .claude: .claude
        case .openCode: .openCode
        }
    }

    @MainActor
    init?(_ session: WorkspaceSession) {
        switch session.provider {
        case .claude: self = .claude
        case .openCode: self = .openCode
        default: return nil
        }
    }
}

/// How a handoff package reaches the Mac a tile runs on (ADR 0063). Both Macs share uid and home
/// path, so the package's absolute paths name the same place there; nothing else is copied.
struct RuntimeHandoffHostTransport: Sendable {
    /// The site name of the other Mac a tile is recorded on and the CLI it was recorded with.
    var site: @Sendable (SessionID) throws -> (name: String, cli: RuntimeHandoffHostCLI)?
    /// Writes each file there at its own path.
    var copy: @Sendable (_ site: String, _ files: [URL]) throws -> Void
    /// SHA-256 of each file there, in order; nil where it is missing.
    var digests: @Sendable (_ site: String, _ files: [URL]) throws -> [String?]

    static let live = Self(
        site: { tile in
            try RemoteSessionService.recorded(tile.rawValue).map { service, record in
                (service.site.name, record.runtime == .openCode ? .openCode : .claude)
            }
        },
        copy: { site, files in
            let host = try liveSite(site)
            let runner = RemoteCommandRunner(site: host)
            for directory in Set(files.map { $0.deletingLastPathComponent().path }) {
                try runner.remote(#"umask 077 && mkdir -p "$1""#, [directory])
                // rsync writes each file under a temporary name, renames it and keeps its 0600; no stdin
                // pipe, so an ssh that ends early fails the copy instead of signalling the app.
                try runner.run(
                    "/usr/bin/rsync",
                    ["-a", "-e", "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=8"]
                        + files.filter { $0.deletingLastPathComponent().path == directory }.map(\.path)
                        + ["\(host.destination):\(remoteShellPath(directory + "/"))"],
                    label: "rsync",
                )
            }
        },
        digests: { site, files in
            let output = try RemoteCommandRunner(site: liveSite(site)).remote(
                #"for f in "$@"; do if [ -f "$f" ]; then /usr/bin/shasum -a 256 "$f" | /usr/bin/cut -d" " -f1; "#
                    + #"else echo -; fi; done"#,
                files.map(\.path),
            )
            let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard lines.count == files.count else { throw NativeControlError("Paketprüfung auf \(site) unlesbar.") }
            return lines.map { $0 == "-" ? nil : $0 }
        },
    )

    /// The remote shell splits rsync's target path: every character that is not plain is escaped,
    /// as `RemoteTranscriptMirror` does for its pushes.
    static func remoteShellPath(_ path: String) -> String {
        path.unicodeScalars.map { scalar in
            let plain = scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar) || "/._-".unicodeScalars.contains(scalar))
            return plain ? String(scalar) : "\\" + String(scalar)
        }.joined()
    }

    private static func liveSite(_ name: String) throws -> RemoteHostSite {
        guard let site = RemoteSessionService.all.first(where: { $0.site.name == name })?.site else {
            throw NativeControlError("Unbekannter Host \(name) für das Übergabepaket.")
        }
        return site
    }
}

/// TC#167 (29.11.2026, Build 2016): the package lay only on this Mac while the tile ran on Inhouse,
/// which found no `RuntimeSessions/<id>` folder and stood still. A tile of another Mac now holds the
/// package at the prompt's own paths with the prompt's SHA before the prompt names it.
enum RuntimeHandoffHostDelivery {
    static func files(_ handoff: RuntimeHandoffFile) -> [URL] {
        [handoff.instructions, handoff.manifest, handoff.journal]
    }

    /// The other Mac a target with this CLI runs on; nil when it runs here (Codex, or no record of it).
    static func host(
        _ tile: SessionID, cli: RuntimeHandoffHostCLI?, transport: RuntimeHandoffHostTransport,
    ) throws -> String? {
        guard let cli, let record = try transport.site(tile), record.cli == cli else { return nil }
        return record.name
    }

    /// The other Mac that now holds the package, nil for a tile of this Mac. Throws when it does not
    /// hold every file unchanged: a prompt that names a missing file is never sent.
    @discardableResult
    static func deliver(
        _ handoff: RuntimeHandoffFile, to tile: SessionID, cli: RuntimeHandoffHostCLI?,
        transport: RuntimeHandoffHostTransport = .live,
    ) throws -> String? {
        guard let site = try host(tile, cli: cli, transport: transport) else { return nil }
        let files = files(handoff)
        let expected = try localDigests(files, manifestDigest: handoff.digest)
        try transport.copy(site, files)
        guard try transport.digests(site, files) == expected else {
            throw NativeControlError("Das Übergabepaket liegt auf \(site) nicht unverändert vor; kein Übergabeprompt.")
        }
        return site
    }

    /// Whether a tile of another Mac lacks the package there or holds a different one.
    static func missingOnHost(
        _ handoff: RuntimeHandoffFile, tile: SessionID, cli: RuntimeHandoffHostCLI?,
        transport: RuntimeHandoffHostTransport = .live,
    ) throws -> Bool {
        guard let site = try host(tile, cli: cli, transport: transport) else { return false }
        let files = files(handoff)
        let expected = try localDigests(files, manifestDigest: handoff.digest)
        return try transport.digests(site, files) != expected
    }

    /// The manifest's SHA is the one the prompt names; a package changed since is no package.
    private static func localDigests(_ files: [URL], manifestDigest: String) throws -> [String?] {
        let digests = try files.map { file in
            try SHA256.hash(data: Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        }
        guard digests[1] == manifestDigest else { throw RuntimeJournalError.invalidLog }
        return digests
    }
}

/// One look per switch whether the package the tile was told to read lies on its host; missing, it
/// is delivered once more and never again. An unreachable host leaves the look for the next poll.
@MainActor
final class RuntimeHandoffHostRedelivery {
    private(set) var settled = false
    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "RuntimeHandoffHost")

    func due(
        _ handoff: RuntimeHandoffFile, tile: SessionID, cli: RuntimeHandoffHostCLI?,
        transport: RuntimeHandoffHostTransport = .live,
    ) async -> Bool {
        guard !settled else { return false }
        do {
            let missing = try await Task.detached(priority: .utility) {
                try RuntimeHandoffHostDelivery.missingOnHost(handoff, tile: tile, cli: cli, transport: transport)
            }.value
            settled = true
            return missing
        } catch {
            let id = tile.rawValue.uuidString, reason = error.localizedDescription
            Self.logger.error("package check \(id, privacy: .public) open: \(reason, privacy: .public)")
            return false
        }
    }
}

extension CockpitRootView {
    /// Before a prompt names the package: a tile of another Mac holds it there (TC#167).
    func deliverRuntimeHandoffToHost(_ handoff: RuntimeHandoffFile, target: WorkspaceSession) async throws {
        let tile = target.id, cli = RuntimeHandoffHostCLI(target)
        try await Task.detached(priority: .userInitiated) {
            if let site = try RuntimeHandoffHostDelivery.deliver(handoff, to: tile, cli: cli) {
                CockpitOrchestrationLog.logger.notice(
                    "runtime handoff on \(site, privacy: .public) for \(tile.rawValue.uuidString, privacy: .public)",
                )
            }
        }.value
    }

    /// The package the target was told to read is missing on its host: once per switch it goes there
    /// again with the same prompt under its own delivery ID, instead of a tile that waits forever.
    /// A failed redelivery rolls the switch back at once; no package there means no acceptance.
    func redeliverMissingHostPackage(
        _ transaction: RuntimeSwitchTransaction, target: WorkspaceSession, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws {
        let id = transaction.intent.inputID
        guard let handoff = transaction.handoff, runtimeSwitchPackageDelivered(transaction.intent),
              CockpitRuntimeSwitchTransactions.inputAuthorizations[id] != nil,
              await adapter.hostPackage.due(handoff, tile: target.id, cli: RuntimeHandoffHostCLI(target))
        else { return }
        CockpitOrchestrationLog.logger.notice(
            "runtime handoff missing on host, delivered once more: \(target.id.rawValue.uuidString, privacy: .public)",
        )
        try await deliverRuntimeSwitchPackage(
            handoff, transaction: transaction, target: target, intentID: Self.runtimeSwitchRedeliveryIntent(id),
        )
    }

    /// The launch itself names the package of a new OpenCode target; its host holds it first.
    func openCodeRuntimeSwitchPrompt(
        _ target: WorkspaceSession, resumes: Bool, handoff: RuntimeHandoffFile,
    ) async throws -> String? {
        let prompt = Self.openCodeLaunchPrompt(target: target, resumes: resumes, package: handoff.startPrompt)
        if prompt != nil {
            try await deliverRuntimeHandoffToHost(handoff, target: target)
        }
        return prompt
    }

    /// A switch without a package (same conversation, native model) has nothing to wait for.
    /// A rejected package was never typed, so no confirmation can follow it (TC#292).
    func runtimeSwitchPackageDelivered(_ intent: RuntimeSwitchIntent) -> Bool {
        guard let phase = NativeInstructionJournal.shared.records["runtime-switch:" + intent.inputID]?.receipt.phase
        else { return true }
        return ![.waiting, .sending, .rejected].contains(phase)
    }

    /// The reason a package was refused for good; the switch then ends at once with it.
    func runtimeSwitchPackageRefusal(_ intent: RuntimeSwitchIntent) -> String? {
        guard let receipt = NativeInstructionJournal.shared.records["runtime-switch:" + intent.inputID]?.receipt,
              receipt.phase == .rejected else { return nil }
        return receipt.detail ?? "ohne genannten Grund."
    }

    nonisolated static func packageRefusedFailure(_ reason: String) -> String {
        "Übergabepaket abgelehnt; die Kachel liegt wieder auf der Quelle. Grund: " + reason
    }

    /// Without a delivered package no confirmation was possible, and the receipt says so.
    nonisolated static func acceptanceFailure(packageDelivered: Bool) -> String {
        guard !packageDelivered else {
            return "Keine native Kontext-/Goalübernahme bestätigt; die Kachel liegt wieder auf der Quelle."
        }
        let minutes = packageLimit.components.seconds / 60
        return "Übergabepaket in \(minutes) Minuten nicht zugestellt; die Kachel liegt wieder auf der Quelle."
    }

    nonisolated static func runtimeSwitchRedeliveryIntent(_ inputID: String) -> String {
        "runtime-switch:" + inputID + ":host-redelivery"
    }
}
