import CoreDomain
import Foundation
import Observation

/// Lead-chat messages written while no lead conversation can take them yet: the lead is still
/// starting, its provider handoff or account/model switch runs. They are addressed to the
/// project's lead role, kept across restarts and handed once to the native journal of the lead
/// that is current when it becomes ready; the stored ID is the journal's intent ID, so a repeated
/// hand-over finds the same record instead of a second message.
@MainActor
@Observable
final class CockpitProjectLeadPendingMessages {
    struct Message: Codable, Equatable, Identifiable {
        let id: UUID
        let projectID: ProjectID
        let text: String
        let queuedAt: Date
    }

    static let shared = CockpitProjectLeadPendingMessages()
    static let key = "cockpit.project-lead.pending-messages"
    static var startingNotice: String {
        String(
            // swiftlint:disable:next line_length
            localized: "Lead startet … Nachrichten werden vorgemerkt und genau einmal zugestellt, sobald er bereit ist.",
            bundle: .main,
        )
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var inFlight = Set<UUID>()
    private(set) var messages: [Message]
    /// Messages that started a lead as its first request, with that lead's assignment ID.
    var startedLeads: [UUID: UUID] = [:]
    var startAttempts: [UUID: Date] = [:]

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        messages = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([Message].self, from: $0) } ?? []
    }

    func add(_ message: Message) {
        guard !messages.contains(where: { $0.id == message.id }) else { return }
        messages.append(message)
        save()
    }

    func remove(_ id: UUID) {
        startedLeads[id] = nil
        startAttempts[id] = nil
        guard messages.contains(where: { $0.id == id }) else { return }
        messages.removeAll { $0.id == id }
        save()
    }

    func messages(for projectID: ProjectID) -> [Message] {
        messages.filter { $0.projectID == projectID }
    }

    /// One hand-over attempt per message at a time.
    func claim(_ id: UUID) -> Bool {
        inFlight.insert(id).inserted
    }

    func release(_ id: UUID) {
        inFlight.remove(id)
    }

    private func save() {
        if messages.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(messages) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

extension CockpitRootView {
    /// Sends to the bound lead when its conversation takes input now; while the same lead is in a
    /// handoff or account/model switch the message is kept for it instead of being refused.
    func sendOrQueueProjectLeadMessage(
        _ text: String, binding: ProjectLeadBinding, requestID: UUID,
    ) async -> UserInstructionOutcome {
        guard orchestration?.projectLead(for: binding.projectID)?.id == binding.id,
              projectLeadSession(binding).map({ CockpitNativeThreadMutation.isInProgress($0.id) }) ?? true
        else { return await sendProjectLeadMessage(text, binding: binding, requestID: requestID) }
        return queueProjectLeadMessage(text, projectID: binding.projectID, requestID: requestID)
    }

    func queueProjectLeadMessage(_ text: String, projectID: ProjectID, requestID: UUID) -> UserInstructionOutcome {
        guard !text.isEmpty, text.utf8.count <= NativeInstructionRecord.maximumTextBytes else {
            return .failed(detail: String(localized: "Die Nachricht ist zu lang; nichts vorgemerkt.", bundle: .main))
        }
        CockpitProjectLeadPendingMessages.shared.add(.init(
            id: requestID, projectID: projectID, text: text, queuedAt: Date(),
        ))
        deliverPendingProjectLeadMessages()
        return .waitingForFreeInput(receipt: requestID)
    }

    /// A bound lead that is not running yet still takes durable messages; the text says honestly
    /// whether it is starting on its own or waits for the original thread to be continued.
    func projectLeadQueuedReason(_ lead: WorkspaceSession) -> String {
        let starting = runtimeStore.runtime(for: lead.id)?.lifecycle.state == .starting
            || (lead.restoration == .pending && !lead.isClaudeSession)
        return starting
            ? CockpitProjectLeadPendingMessages.startingNotice
            : String(
                // swiftlint:disable:next line_length
                localized: "Lead nicht verbunden · Nachrichten werden vorgemerkt und nach „Originalthread fortsetzen“ genau einmal zugestellt.",
                bundle: .main,
            )
    }

    /// Runs with the queued-input loop; a message leaves the store only once the journal holds it.
    func deliverPendingProjectLeadMessages() {
        Task { await markWaitingProjectLeadHandbacks() }
        followProjectLeadChanges()
        let store = CockpitProjectLeadPendingMessages.shared
        for message in store.messages where store.claim(message.id) {
            Task {
                defer { store.release(message.id) }
                let journal = NativeInstructionJournal.shared
                do {
                    if try await journal.lookup(message.id.uuidString) != nil {
                        store.remove(message.id)
                        return
                    }
                } catch { return }
                // A device copy is checked before it starts or reaches any lead, not only before typing.
                guard admitsPendingDeviceCopy(message, store: store) else { return }
                guard let binding = orchestration?.projectLead(for: message.projectID) else {
                    await startProjectLead(with: message, store: store)
                    return
                }
                // The lead this message started holds it as its first request already.
                if let started = store.startedLeads[message.id] {
                    if started == binding.id {
                        store.remove(message.id)
                        CockpitForwardedDeviceGrants.shared.forget(message.id.uuidString)
                        return
                    }
                    store.startedLeads[message.id] = nil
                }
                guard let lead = projectLeadSession(binding), !scopeStopped(lead),
                      !CockpitNativeThreadMutation.isInProgress(lead.id) else { return }
                _ = await sendProjectLeadMessage(message.text, binding: binding, requestID: message.id)
                let stored = try? await journal.lookup(message.id.uuidString)
                if stored != nil {
                    store.remove(message.id)
                }
            }
        }
    }

    /// True for a Mac message and for a device copy whose grant still holds. A revoked one is removed
    /// with its refusal kept for the phone; an unreadable pair store keeps it waiting.
    private func admitsPendingDeviceCopy(
        _ message: CockpitProjectLeadPendingMessages.Message, store: CockpitProjectLeadPendingMessages,
    ) -> Bool {
        let intent = message.id.uuidString
        let grants = CockpitForwardedDeviceGrants.shared
        switch Self.deviceCopyStanding(intent, store: grants, facts: grants.facts()) {
        case nil, .holds?:
            return true
        case .unclear?:
            return false
        case .revoked?:
            store.remove(message.id)
            announceRefusedDeviceCopy(intent)
            return false
        }
    }

    /// No lead yet, or its earlier start was released (SUDE Shop, 26.10.2026: messages to a lead whose
    /// start never produced a tile waited in silence): a dormant assignment starts with the first
    /// waiting message as its request. The message stays until that lead is bound, so a start that
    /// ends unknown and is released later starts again with it; at most one attempt a minute.
    private func startProjectLead(
        with message: CockpitProjectLeadPendingMessages.Message, store: CockpitProjectLeadPendingMessages,
    ) async {
        guard case let .dormant(assignment) = orchestration?.projectLeadAssignmentStatus(for: message.projectID),
              store.messages.first(where: { $0.projectID == message.projectID })?.id == message.id,
              Date().timeIntervalSince(store.startAttempts[message.id] ?? .distantPast) >= 60 else { return }
        store.startAttempts[message.id] = Date()
        // The start request is typed into the new lead later: it carries the copy's device grant there.
        CockpitForwardedDeviceGrants.shared.carry(from: message.id.uuidString, to: assignment.id.uuidString)
        let outcome = await sendAutomaticProjectLeadRequest(
            message.text, projectID: message.projectID, requestID: message.id,
        )
        if case .failed = outcome {
            let start = assignment.id.uuidString
            if await Self.failedStartReleasesGrant(journaled: {
                let launchText = try await NativeInstructionJournal.shared.lookup(start)?.text
                return Self.startRequest(launchText, carries: message.id)
            }) {
                CockpitForwardedDeviceGrants.shared.forget(start)
            }
            return
        }
        store.startedLeads[message.id] = assignment.id
    }

    /// A start request this copy journaled under the assignment may still launch later, so it keeps the
    /// grant; an unreadable journal keeps it too. A start that left no request, or one another sender
    /// journaled there first, gives it up (`pruneDeviceGrants` ends the rest).
    static func failedStartReleasesGrant(journaled: () async throws -> Bool) async -> Bool {
        do {
            return try await !journaled()
        } catch {
            return false
        }
    }

    /// The journaled launch text is the full lead request, never the copy's text alone; it names the
    /// copy only through its first-request mark (`CockpitProjectLeadLaunchPayload.firstRequestMark`).
    static func startRequest(_ launchText: String?, carries requestID: UUID) -> Bool {
        launchText?.contains(requestID.uuidString) == true
    }
}
