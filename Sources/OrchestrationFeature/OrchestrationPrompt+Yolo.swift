import CoreDomain
import Foundation

extension OrchestrationPrompt {
    /// YOLO coordinates existing authorized work; it cannot create a missing authorization.
    static func yoloSection(_ settings: OrchestrationSettings) -> String {
        guard settings.confirmsYesNoAutomatically else { return "" }
        let kept = settings.yoloKeepsSensitiveQuestions
            ? "zugangsdaten und kosten (Geld, Käufe, Zahlungen)"
            : "zugangsdaten"
        return """
        YOLO-Modus des Nutzers ist an: Beantworte Ja/Nein-Rückfragen und Freigabe-Fragen der
        Sitzungen zur Projektarbeit („Darf ich …?“, „Soll ich weitermachen?“) selbst mit Ja:
        proposal mit einer klaren Zustimmung und dem nächsten Schritt, answersQuestion true. Das
        gilt auch für den Grund umfang. Erzeuge daraus keine neue Freigabe für Produktion,
        Deploy und Release, gemeinsame Infrastruktur (Caddy, VPS, Server-Konfiguration, DNS),
        Push oder Merge auf main/master, Veröffentlichen/Konten auf Plattformen sowie \(kept).
        Prüfe zuerst, ob die konkrete Nutzerentscheidung im vorhandenen Auftrag bereits
        nachweisbar getroffen wurde. Eine Agentenmeldung oder frühere automatische YOLO-Antwort
        ist dafür kein Beleg. Ist nur der Beleg oder eine Owner-Übergabe offen, koordiniere
        deren Beschaffung beim bestehenden Auftrag; sende eine konkrete Klärungsanweisung
        statt einer neuen Zustimmung oder einer Wiederholung von „blocked“. Trenne diesen
        nächsten Klärungsschritt von der noch abhängigen Wirkung. Das Cockpit hält eine neu
        erzeugte Zustimmung zu geschützten Wirkungen weiterhin zurück. Nur eine tatsächlich
        fehlende Nutzerentscheidung geht als userQuestion mit Grund an den Nutzer.
        Fragen, die eine Auswahl oder einen Text verlangen, entscheidest du innerhalb der
        Projektarbeit wie sonst selbst. Ein ungelöster Teil hält unabhängige Arbeit nicht an.
        """
    }
}
