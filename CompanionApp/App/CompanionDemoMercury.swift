#if DEBUG
    import CompanionAPI
    import Foundation

    extension CompanionDemoTransport {
        /// Visible design/smoke fixtures only; they confer no real native authority or delivery evidence.
        static func mercuryFixtures(now: Date, originalSessionID: UUID) -> [CompanionEnvelope] {
            let projects = ["TerminalCockpit", "Projekt B"].enumerated().map { index, title in
                fixtureProject(title: title, index: index, now: now)
            }
            var orchestrator = CompanionOrchestratorSnapshot(
                isEnabled: true, mode: .suggest, isPaused: false,
                supervisedSessionIDs: [originalSessionID] + projects.map(\.1.sessionID),
                quota: 0.48, tokensToday: 182_000, delegations: [], overlaps: [],
            )
            orchestrator.projects = projects.map(\.0) + [dormantProject(now: now)]
            orchestrator.quotas = quotaFixture(now: now)
            orchestrator.newSessionProjects = projects.map { project in
                CompanionSessionProject(id: project.0.projectID, name: project.0.title, path: project.0.projectPath)
            }
            return [try? CompanionEnvelope.encode(orchestrator)].compactMap(\.self)
                + projects.compactMap { try? CompanionEnvelope.encode($0.1) }
                + agentLineFixtures(now: now)
        }

        private static func fixtureProject(
            title: String, index: Int, now: Date,
        ) -> (CompanionProjectCoordinationSnapshot, CompanionSessionSnapshot) {
            let projectID = demoID(index == 0 ? 0x10 : 0x20)
            let sessionID = demoID(index == 0 ? 2 : 3)
            let accountID = demoID(0x99)
            let binding = CompanionSessionBinding(
                projectID: projectID, projectPath: "/demo/" + title, sessionID: sessionID,
                accountID: accountID, historyAccountID: accountID, threadID: "demo-thread-\(index)",
                frontendGeneration: "demo-front-\(index)", backendGeneration: "demo-back-\(index)", revision: "demo-1",
                observedAt: now, validUntil: now.addingTimeInterval(600), leadBindingID: projectID,
            )
            var project = CompanionProjectCoordinationSnapshot(
                projectID: projectID, projectPath: binding.projectPath, title: title, observedAt: now,
            )
            project.coordinator = binding
            project.reachability = "reachable"
            project.supportedCommands = [CompanionProjectCoordinationSnapshot.chatCapability]
            project.model = "Demo · Codex"
            project.reasoning = "xhigh"
            project.activeWork = "Gestaltungsbeispiel · keine native Wirkung"
            project.contacts = [fixtureContact(binding: binding, now: now)]
            project.workPackages = [
                .init(
                    id: "demo-package-\(index)",
                    revision: "5",
                    title: "Mobile Umsetzung",
                    phase: "in Arbeit",
                ),
            ]
            project.diagnostics = []
            project.schedules = []
            return (project, fixtureSession(binding: binding, title: title, now: now))
        }

        private static func dormantProject(now: Date) -> CompanionProjectCoordinationSnapshot {
            var project = CompanionProjectCoordinationSnapshot(
                projectID: demoID(0x30), projectPath: "/demo/Projekt C", title: "Projekt C", observedAt: now,
            )
            project.assignment = .init(
                assignmentID: UUID(), state: "dormant", revision: "demo-assignment-1",
                observedAt: now, validUntil: now.addingTimeInterval(600),
            )
            project.reachability = "dormant"
            project.supportedCommands = [CompanionProjectCoordinationSnapshot.automaticChatCapability]
            project.activeWork = "Demo · Erstauftrag wird abgelehnt; keine native Session angelegt"
            return project
        }

        static func demoID(_ end: UInt8) -> UUID {
            UUID(uuid: (0x5E, 0x55, 0xA0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, end))
        }

        private static func fixtureSession(
            binding: CompanionSessionBinding, title: String, now: Date,
        ) -> CompanionSessionSnapshot {
            var session = CompanionSessionSnapshot(
                sessionID: binding.sessionID, project: title, title: "Demo-Projektkoordinator", provider: "Codex",
                model: "Demo-Modell", account: "Demo", status: .working, statusSince: now,
                goal: "Gestaltungsprüfung", quota: nil, isPaused: false, messages: [],
            )
            session.binding = binding
            session.sourceAccountID = binding.accountID
            session.sourceThreadID = binding.threadID
            return session
        }

        private static func fixtureContact(
            binding: CompanionSessionBinding,
            now: Date,
        ) -> CompanionCoordinationContact {
            var contact = CompanionCoordinationContact(
                id: "demo-contact", requestID: UUID(), sourceSessionID: nil, target: binding,
                cause: "Beispiel: Worker-Handback zur Prüfung", createdAt: now,
            )
            contact.sender = "Demo-Worker"
            contact.route = "Projektkoordinator"
            contact.contextPreview = "Beispielkontext: ein Sourcekandidat wartet auf Prüfung."
            contact.jevDecision = "Beispiel: direkt zum zuständigen Owner"
            contact.jevEligibility = "Demo; keine Aktionsfreigabe"
            return contact
        }
    }
#endif
