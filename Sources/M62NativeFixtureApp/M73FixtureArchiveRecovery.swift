import CoreDomain
import Foundation

actor FixtureArchiveRecoveryState {
    static let probeThreadID = "62000000-0000-0000-0000-000000000008"

    private enum Phase: Equatable, Sendable {
        case archived
        case rejectsFirstConfirmation
        case awaitsFreshConfirmation
        case confirmed
    }

    private struct Probe: Sendable {
        var phase = Phase.archived
        var unarchiveCommandCount = 0
        var catalogConfirmationCount = 0
    }

    private var probes: [FixtureArchiveRecoveryKey: Probe]

    init(identities: [FixtureIdentity]) {
        probes = Dictionary(uniqueKeysWithValues: identities.flatMap { identity in
            identity.sessions.compactMap { session in
                guard session.initiallyArchived else { return nil }
                return (
                    FixtureArchiveRecoveryKey(accountID: identity.id, threadID: session.threadID),
                    Probe(),
                )
            }
        })
    }

    func acceptUnarchive(accountID: AccountID, threadID: String) throws {
        let key = FixtureArchiveRecoveryKey(accountID: accountID, threadID: threadID)
        guard var probe = probes[key] else {
            throw FixtureArchiveRecoveryError.sessionUnavailable
        }
        probe.unarchiveCommandCount += 1
        if probe.phase == .archived {
            probe.phase = .rejectsFirstConfirmation
        }
        probes[key] = probe
    }

    func prepareCatalogPage(accountID: AccountID, archived: Bool) throws {
        guard !archived else { return }
        let keys = probes.keys
            .filter { $0.accountID == accountID }
            .sorted { $0.threadID < $1.threadID }
        for key in keys {
            guard var probe = probes[key] else { continue }
            switch probe.phase {
            case .archived, .confirmed:
                continue
            case .rejectsFirstConfirmation:
                probe.catalogConfirmationCount += 1
                probe.phase = .awaitsFreshConfirmation
                probes[key] = probe
                throw FixtureArchiveRecoveryError.firstConfirmationUnavailable
            case .awaitsFreshConfirmation:
                probe.catalogConfirmationCount += 1
                probe.phase = .confirmed
                probes[key] = probe
            }
        }
    }

    func presentations(
        accountID: AccountID,
        sessions: [FixtureSession],
    ) -> [FixtureSessionPresentation] {
        sessions.map { session in
            let key = FixtureArchiveRecoveryKey(accountID: accountID, threadID: session.threadID)
            guard let probe = probes[key] else {
                return FixtureSessionPresentation(
                    session: session,
                    archived: session.initiallyArchived,
                    preview: session.preview,
                )
            }
            let archived = probe.phase != .confirmed
            let preview = archived
                ? session.preview
                : "E2E-Beleg: Wiederherstellungsbefehl \(probe.unarchiveCommandCount)× · "
                + "Katalogbestätigung \(probe.catalogConfirmationCount)×"
            return FixtureSessionPresentation(
                session: session,
                archived: archived,
                preview: preview,
            )
        }
    }
}

private struct FixtureArchiveRecoveryKey: Hashable, Sendable {
    let accountID: AccountID
    let threadID: String
}

struct FixtureSessionPresentation: Sendable {
    let session: FixtureSession
    let archived: Bool
    let preview: String
}

private enum FixtureArchiveRecoveryError: LocalizedError {
    case firstConfirmationUnavailable
    case sessionUnavailable

    var errorDescription: String? {
        switch self {
        case .firstConfirmationUnavailable:
            "Absichtlicher Fixture-Zwischenzustand: erste Katalogbestätigung nicht verfügbar."
        case .sessionUnavailable:
            "Die archivierte Fixture-Session ist für diesen Account nicht verfügbar."
        }
    }
}
