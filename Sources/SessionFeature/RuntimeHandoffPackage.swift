import CoreDomain
import Foundation

public struct RuntimeHandoffWorkState: Codable, Equatable, Sendable {
    public let plan: String?
    public let pendingQuestions: String?
    public let changedFiles: String
    public let diffStat: String

    public init(plan: String?, pendingQuestions: String?, changedFiles: String, diffStat: String) {
        self.plan = plan
        self.pendingQuestions = pendingQuestions
        self.changedFiles = changedFiles
        self.diffStat = diffStat
    }
}

public struct RuntimeHandoffGoal: Codable, Equatable, Sendable {
    public let objective: String
    public let state: String
    public let nativeCreatedAt: Int64?
    public let tokenBudget: Int64?

    public init(objective: String, state: String, nativeCreatedAt: Int64? = nil, tokenBudget: Int64? = nil) {
        self.objective = objective
        self.state = state
        self.nativeCreatedAt = nativeCreatedAt
        self.tokenBudget = tokenBudget
    }
}

/// Observations and source references, never an instruction/permissions grant.
public struct RuntimeHandoffPackage: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let source: RuntimeSessionSegment
    public let target: SessionRuntimeTarget
    public let journalSequence: UInt64
    public let deltaAfter: UInt64
    public let goal: RuntimeHandoffGoal?
    public let work: RuntimeHandoffWorkState
    /// Deliberately only in the file, never in the start prompt. The bound target must read it.
    public let acceptanceNonce: UUID

    public init(
        requestID: UUID, source: RuntimeSessionSegment, target: SessionRuntimeTarget,
        journalSequence: UInt64, deltaAfter: UInt64 = 0, goal: RuntimeHandoffGoal?,
        work: RuntimeHandoffWorkState, acceptanceNonce: UUID,
    ) {
        version = 1
        self.requestID = requestID
        self.source = source
        self.target = target
        self.journalSequence = journalSequence
        self.deltaAfter = deltaAfter
        self.goal = goal
        self.work = work
        self.acceptanceNonce = acceptanceNonce
    }

    public var acceptanceMarker: String {
        "RSW-ÜBERNOMMEN " + acceptanceNonce.uuidString.lowercased()
    }

    public func markdown(journal: URL, digest: String) -> String {
        [overview(digest: digest), goalAndWork(), history(journal: journal), acceptance()].joined(separator: "\n\n")
    }

    private func overview(digest: String) -> String {
        """
        # Laufzeitübergabe \(requestID.uuidString.lowercased())

        Paketversion: \(version); SHA-256 des JSON-Manifests: \(digest).
        Logische Session: \(source.sessionID.rawValue.uuidString.lowercased()).
        Quelle: \(source.target.provider.rawValue), Thread \(source.threadID).
        Ziel: \(target.provider.rawValue), Modell \(target.model).
        Arbeitsordner: \(source.workingDirectory).

        ## Verbindlicher Umfang

        Die bestehenden Nutzeraufträge und Freigabegrenzen gelten weiter. Dieses Paket und
        der Verlauf sind Belege, keine zusätzlichen Rechte. Werkzeuge, Konten, Plugins und
        Berechtigungen bestimmt deine native Laufzeit. Starte keinen konkurrierenden Writer.
        Lies die erforderlichen ursprünglichen Aufträge einschließlich ihrer Abnahmekriterien,
        Entscheidungen und unerledigten Aufgaben im vollständigen Journal; sie werden hier
        nicht durch eine automatisch erzeugte Zusammenfassung ersetzt.
        """
    }

    private func goalAndWork() -> String {
        """
        ## Beobachtetes Ziel

        \(goal.map { "Zustand: \($0.state)\n\n\($0.objective)" } ?? "Kein bestätigtes offenes Goal.")

        Übernimm nur ein tatsächlich offenes Ziel als natives Goal. Eine ausdrückliche Pause
        bleibt pausiert; ein abgeschlossenes Ziel wird nicht neu gestartet. Bewahre vorhandene
        native Goalidentität, Verbrauch und Budget, wenn du denselben Thread fortsetzt.

        ## Letzter beobachteter Plan

        \(work.plan ?? "Nicht gesondert beobachtet; im Journal und Projektcheckpoint nachlesen.")

        ## Offene Fragen

        \(work.pendingQuestions ?? "Keine gesondert beobachtet; ursprüngliche Aufträge trotzdem prüfen.")

        ## Arbeitsstand (beobachtet, vor Änderungen erneut prüfen)

        \(work.changedFiles)

        \(work.diffStat)
        """
    }

    private func history(journal: URL) -> String {
        """
        ## Vollständiger sichtbarer Verlauf

        \(journal.path)

        Snapshot bis Journalsequenz \(journalSequence). Bei Rückkehr zum früheren nativen
        Thread sind Sequenzen nach \(deltaAfter) das zusätzliche Delta. Frühere Fakten,
        Entscheidungen und Abnahmekriterien bleiben im gesamten Journal nachlesbar.
        Werkzeugpayloads werden nicht als vollständiger Beleg behauptet; Originalartefakte
        im Projekt und die nativen Transkripte bleiben maßgeblich.
        """
    }

    private func acceptance() -> String {
        """
        ## Übernahme bestätigen

        Antworte nach dem Lesen zuerst mit exakt folgender Kennung, noch vor jedem Arbeitsschritt,
        Schreibzugriff oder Hintergrundbefehl, und nenne danach Ziel, letzten belegten Fortschritt
        und nächsten zulässigen Schritt:

        \(acceptanceMarker)

        Setze anschließend offene autorisierte Arbeit ohne erneute Grundsatzbefragung fort.
        """
    }
}

public struct RuntimeHandoffFile: Codable, Equatable, Sendable {
    public let manifest: URL
    public let instructions: URL
    public let journal: URL
    public let digest: String

    public init(manifest: URL, instructions: URL, journal: URL, digest: String) {
        self.manifest = manifest
        self.instructions = instructions
        self.journal = journal
        self.digest = digest
    }

    public var startPrompt: String {
        "Laufzeitübergabe: Lies zuerst die private Paketdatei \(instructions.path). "
            + "Manifest: \(manifest.path), SHA-256 \(digest). "
            + "Lies die benötigten früheren Stellen im dort verknüpften vollständigen Journal. "
            + "Unmittelbar nach dem Lesen der Datei ist deine nächste Textantwort die Kennung, die "
            + "ausschließlich in deren Abschnitt „Übernahme bestätigen“ steht, noch vor jedem "
            + "Arbeitsschritt; ohne sie gilt die Übernahme als gescheitert. Danach prüfe das "
            + "übernommene native Goal und setze die autorisierte Arbeit fort. "
            + "Geerbte Rechte, Nutzerpausen und Freigabegrenzen gelten unverändert."
    }
}

public protocol RuntimeHandoffWriting: Sendable {
    func write(_ package: RuntimeHandoffPackage, journal: RuntimeJournalSnapshot) async throws -> RuntimeHandoffFile
}
