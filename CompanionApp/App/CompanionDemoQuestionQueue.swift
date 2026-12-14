#if DEBUG
    import CompanionAPI
    import Foundation

    extension CompanionDemoTransport {
        /// A full "Jetzt" (`--demo-question-queue`): with the demo's own question eight that this
        /// iPhone answers, of every kind, and 28 questions about board tickets, as on a busy day.
        static func questionQueueFixtures(now: Date) -> [CompanionEnvelope] {
            let here = answerableQuestions(now: now).enumerated().map { index, item in
                var numbered = item
                numbered.shortID = "Q\(33 + index)"
                return numbered
            }
            let tickets = (0 ..< 28).map { index in
                let project = ["BetterIPTV", "projectx", "eingang"][index % 3]
                var question = CompanionQuestion(
                    questionID: "board:vossmedien/\(project)#\(300 + index):demo", sessionID: demoID(0x70),
                    project: project, text: ticketTitles[index % ticketTitles.count], route: .macOnly,
                    askedAt: now.addingTimeInterval(-3600 * Double(2 + index)), isTimeSensitive: false,
                )
                question.boardIssue = "vossmedien/\(project)#\(300 + index)"
                question.shortID = "Q\(40 + index)"
                return question
            }
            let sessions = Dictionary(grouping: here, by: \.sessionID).compactMap { sessionID, questions in
                questions.first.map { question in
                    CompanionSessionSnapshot(
                        sessionID: sessionID, project: question.project, title: "Worker", provider: "Claude",
                        model: "Opus 5.5", account: "Demo", status: .waiting, statusSince: question.askedAt,
                        goal: nil, quota: nil, isPaused: false, messages: [],
                    )
                }
            }
            return (here + tickets).compactMap { try? CompanionEnvelope.encode($0) }
                + sessions.compactMap { try? CompanionEnvelope.encode($0) }
        }

        private static let ticketTitles = [
            "VisionQuest-Episoden laden über das Listing nicht",
            "Schlafzimmer-TV .35 einschalten, Update 1.0.1 einspielen",
            "Fernsteuerung auf dem TV G2 testen (nach Nutzerfreigabe)",
            "Öffnungszeiten aus Google oder vom Betrieb?",
        ]

        private static func answerableQuestions(now: Date) -> [CompanionQuestion] {
            var approval = question("demo-approval", 0x41, "AhoiBrowser", """
            Darf ich den Sammel-Kandidaten mit #94 auf Inhouse bauen?
            """, route: .delegation, minutes: 6, now: now)
            approval.kind = .delegation

            var dialog = question("demo-dialog", 0x42, "vsmBooking", """
            Welche Variante der Buchungsseite soll in die Demo?
            """, route: .terminal, minutes: 14, now: now)
            dialog.kind = .dialog
            dialog.choices = [
                .init(number: 1, label: "Variante A, ruhig"), .init(number: 2, label: "Variante B, mit Bild"),
                .init(number: 3, label: "Beide als Test"),
            ]
            dialog.allowsFreeText = true

            var verdict = question(
                "board:vossmedien/BetterIPTV#328:demo", 0x43, "BetterIPTV",
                "VisionQuest-Episoden laden über das Listing", route: .macOnly, minutes: 55, now: now,
            )
            verdict.boardIssue = "vossmedien/BetterIPTV#328"
            verdict.offersBoardVerdict = true

            var options = question("demo-options", 0x44, "MessingNo", """
            Soll die Erinnerung auch am Wochenende klingeln?
            """, route: .terminal, minutes: 80, now: now)
            options.textOptions = [
                .init(key: "a", label: "Ja", answer: "Ja, auch am Wochenende"),
                .init(key: "b", label: "Nur werktags", answer: "Nein, nur werktags"),
            ]

            return [
                approval, dialog, verdict, options,
                question("demo-text-1", 0x45, "projectx", """
                Sollen die Öffnungszeiten aus Google kommen oder pflegt sie der Betrieb selbst?
                """, route: .terminal, minutes: 31, now: now),
                question("demo-text-2", 0x46, "Location Guru", """
                Die Karte lädt jetzt in 1,2 s statt 3,4 s. Die Marker bündle ich ab Zoomstufe 11.

                Soll ich die Bündelung auch in der Listenansicht zeigen, oder reicht sie auf der Karte?
                """, route: .terminal, minutes: 47, now: now),
                question("demo-text-3", 0x47, "TerminalCockpit", """
                Welchen Namen soll der neue Reiter bekommen?
                """, route: .terminal, minutes: 120, now: now),
            ]
        }

        private static func question(
            _ id: String, _ session: UInt8, _ project: String, _ text: String, route: CompanionQuestion.Route,
            minutes: Double, now: Date,
        ) -> CompanionQuestion {
            CompanionQuestion(
                questionID: id, sessionID: demoID(session), project: project, text: text, route: route,
                askedAt: now.addingTimeInterval(-60 * minutes), isTimeSensitive: false,
            )
        }
    }
#endif
