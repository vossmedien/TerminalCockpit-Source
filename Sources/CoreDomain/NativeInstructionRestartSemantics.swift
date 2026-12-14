import Foundation

/// What an app restart means for one stored native input, per fact and stored phase.
///
/// Two rules hold for every row: an effect is claimed durably before it happens (`waiting` to
/// `sending`, `planned` to `launching`; only a committed compare-and-swap grants the transport or
/// the launch), and an interrupted send becomes `unknown` — it is never repeated. A missing native
/// turn after a restart is not proof that nothing was sent, so `unknown` is only reconciled, until
/// 72 hours without a change close it unsent (`NativeInstructionReceipt.canRetireAsStale`).
/// `NativeInstructionTransition` and `NativeInstructionJournal` enforce both rules; this table
/// states them and is diagnostic/UI copy, never prompt body.
public enum NativeInstructionRestartSemantics {
    /// The four inputs the cockpit writes into a native session, by authorization scope.
    public enum Fact: String, CaseIterable, Sendable {
        /// A worker's start text (`worker-handoff`, `autonomous-worker`).
        case workerBrief
        /// A worker's result on its way to the lead (`worker-report`).
        case leadReport
        /// A lead's handback into a worker session (`lead-handback`).
        case handback
        /// A note between sessions (`session-note`, `external-note`).
        case note
    }

    /// One cell of the fact × phase table.
    public struct Row: Equatable, Sendable {
        public let fact: Fact
        public let phase: NativeInstructionReceipt.Phase
        /// German restart meaning. Diagnostic/UI copy only, never sent as prompt text.
        public let meaning: String
        /// True only for `waiting`: it may be sent after a restart once its claim, target and
        /// authority were checked again. Every other phase never sends again.
        public let maySendAfterRestart: Bool
    }

    public static let facts: [Fact] = Fact.allCases
    /// Every stored phase. A new phase needs a row in each exhaustive switch in this file.
    public static let phases: [NativeInstructionReceipt.Phase] = NativeInstructionReceipt.Phase.allCases
    /// All rows, one per fact and phase; `NativeInstructionRestartSemanticsTests` checks completeness.
    public static let rows: [Row] = facts.flatMap { fact in phases.map { row(for: fact, phase: $0) } }

    public static func row(for fact: Fact, phase: NativeInstructionReceipt.Phase) -> Row {
        Row(
            fact: fact, phase: phase, meaning: meaning(for: fact, phase: phase),
            maySendAfterRestart: maySendAfterRestart(phase),
        )
    }

    /// Only `waiting` may still be sent; the caller repeats claim, target and authority checks.
    public static func maySendAfterRestart(_ phase: NativeInstructionReceipt.Phase) -> Bool {
        switch phase {
        case .waiting: true
        case .sending, .submitted, .accepted, .unknown, .rejected, .failed, .resultSubmitted, .verified:
            false
        }
    }

    private static func meaning(for fact: Fact, phase: NativeInstructionReceipt.Phase) -> String {
        switch fact {
        case .workerBrief: workerBrief(phase)
        case .leadReport: leadReport(phase)
        case .handback: handback(phase)
        case .note: note(phase)
        }
    }
}

private extension NativeInstructionRestartSemantics {
    static func workerBrief(_ phase: NativeInstructionReceipt.Phase) -> String {
        switch phase {
        case .waiting:
            "Bleibt liegen; nach dem Neustart werden Ziel, Rechte und Autorität erneut geprüft und erst "
                + "dann getippt. Ein geplanter Start beginnt nur über den Claim planned → launching, "
                + "ein gebundener Start nutzt den bestehenden Prozess."
        case .sending:
            "Abgebrochen = unknown, nie wiederholt: Der Startversuch kann Bytes hinterlassen haben; "
                + "nach dem Neustart wird nur der bestehende Thread abgeglichen."
        case .submitted:
            "Eingereicht, native Annahme unbelegt: nach dem Neustart nur über den Worker-Thread belegen, "
                + "keinen zweiten Starttext senden."
        case .accepted:
            "Der native Turn ist belegt: nach dem Neustart werden nur Fortschritt und Ergebnis gelesen, "
                + "der Starttext wird nie erneut gesendet."
        case .unknown:
            "Nur abgleichen, nie erneut senden. Einzige Ausnahme: ein Claude-Starttext, den Transkript "
                + "und Hook-Quittung als nie angekommen belegen, kehrt genau einmal nach waiting zurück "
                + "(unsentRedeliveryAt)."
        case .rejected:
            "Endgültig abgelehnt und bleibt es; ein neuer Auftrag braucht neue Autorität statt eines "
                + "erneuten Versands."
        case .failed:
            "Endgültig gescheitert; nach dem Neustart kein erneuter Start."
        case .resultSubmitted:
            "Ergebnis ist eingereicht: nach dem Neustart wird es gelesen und zugeordnet, der Starttext "
                + "nicht erneut gesendet."
        case .verified:
            "Belegt und abgeschlossen; nach dem Neustart gibt es nichts zu senden."
        }
    }

    static func leadReport(_ phase: NativeInstructionReceipt.Phase) -> String {
        switch phase {
        case .waiting:
            "Bleibt liegen; nach dem Neustart werden Bericht-Autorität, Lead-Bindung und Ziel erneut "
                + "geprüft und erst dann getippt."
        case .sending:
            "Abgebrochen = unknown, nie wiederholt: Der Bericht kann den Lead erreicht haben; nach dem "
                + "Neustart nur abgleichen."
        case .submitted:
            "Eingereicht, Annahme unbelegt: nach dem Neustart nur über den Lead-Thread belegen, nicht "
                + "erneut senden."
        case .accepted:
            "Der Lead hat den Bericht angenommen: nach dem Neustart nur noch Zuordnung und Abschluss "
                + "lesen."
        case .unknown:
            "Nur abgleichen, nie erneut senden; ein doppelter Bericht beim Lead bleibt aus."
        case .rejected:
            "Endgültig abgelehnt und bleibt es; eine erneute Zustellung braucht einen neuen Bericht mit "
                + "eigener Autorität."
        case .failed:
            "Endgültig gescheitert; der Bericht wird nach dem Neustart nicht erneut gesendet."
        case .resultSubmitted:
            "Der Bericht liegt beim Lead: nach dem Neustart nur lesen und abschließen."
        case .verified:
            "Belegt und abgeschlossen; nach dem Neustart nichts zu senden."
        }
    }

    static func handback(_ phase: NativeInstructionReceipt.Phase) -> String {
        switch phase {
        case .waiting:
            "Bleibt liegen; nach dem Neustart werden Lead-Bindung und aktuelles Ziel erneut geprüft. "
                + "Eine ungesendete Rückgabe darf ihrem Lead auf sein anderes Konto folgen, sonst wird "
                + "sie abgelehnt statt gesendet."
        case .sending:
            "Abgebrochen = unknown, nie wiederholt; nach dem Neustart nur abgleichen."
        case .submitted:
            "Eingereicht, Annahme unbelegt: nach dem Neustart nur über den Lead-Thread belegen, nicht "
                + "erneut senden."
        case .accepted:
            "Der Lead hat die Rückgabe angenommen: nach dem Neustart nur noch den weiteren Lauf lesen."
        case .unknown:
            "Nur abgleichen, nie erneut senden; eine zweite Rückgabe an denselben Lead bleibt aus."
        case .rejected:
            "Endgültig abgelehnt, etwa nach geänderter Zielbindung; ein neuer Handback braucht neue "
                + "Autorität."
        case .failed:
            "Endgültig gescheitert; nach dem Neustart kein erneuter Versand."
        case .resultSubmitted:
            "Als Ergebnis eingereicht: nach dem Neustart nur lesen und abschließen, nicht erneut senden."
        case .verified:
            "Belegt und abgeschlossen; nach dem Neustart nichts zu senden."
        }
    }

    static func note(_ phase: NativeInstructionReceipt.Phase) -> String {
        switch phase {
        case .waiting:
            "Bleibt liegen; nach dem Neustart wird die Notiz gegen die aktuelle Zielbindung geprüft. "
                + "Passt sie nicht mehr, wird sie abgelehnt (PEER_TARGET_BINDING_CHANGED) statt gesendet."
        case .sending:
            "Abgebrochen = unknown, nie wiederholt; nach dem Neustart nur abgleichen."
        case .submitted:
            "Eingereicht, Annahme unbelegt: nach dem Neustart nur über den Ziel-Thread belegen, nicht "
                + "erneut senden."
        case .accepted:
            "Die Notiz ist angenommen: nach dem Neustart nichts weiter zu tun, kein zweiter Versand."
        case .unknown:
            "Nur abgleichen, nie erneut senden; auch ein alter interner Drosselungshinweis wird nur "
                + "abgeschlossen."
        case .rejected:
            "Endgültig abgelehnt oder als veraltet erkannt und bleibt es; eine neue Notiz ist ein neuer "
                + "Auftrag."
        case .failed:
            "Endgültig gescheitert; nach dem Neustart kein erneuter Versand."
        case .resultSubmitted:
            "Als Ergebnis eingereicht: nach dem Neustart nur lesen, nicht erneut senden."
        case .verified:
            "Belegt und abgeschlossen; nach dem Neustart nichts zu senden."
        }
    }
}
