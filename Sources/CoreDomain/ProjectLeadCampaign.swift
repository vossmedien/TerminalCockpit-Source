import Foundation

/// A user-authorized, ordered project pass. It never grants a later project authority until the
/// preceding lead has returned a bound, durable campaign receipt.
public struct ProjectLeadCampaign: Codable, Equatable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable { case active, parked, completed }

    public struct Delivery: Codable, Equatable, Sendable {
        public enum Status: String, Codable, Sendable { case pending, dispatched, completed, parked }

        /// Durable, structured lead receipt. Prose is evidence only; identity checks happened before persistence.
        public struct Result: Codable, Equatable, Sendable {
            public let outcome: DelegationOutcome
            public let summary: String
            public let path: String
            public let nextStep: String
            public let reportedAt: Date

            public init(outcome: DelegationOutcome, summary: String, path: String, nextStep: String, reportedAt: Date) {
                self.outcome = outcome
                self.summary = summary
                self.path = path
                self.nextStep = nextStep
                self.reportedAt = reportedAt
            }
        }

        public let projectID: ProjectID
        /// A campaign-specific native input identity. It is deliberately different from the
        /// original chat request so journal claims for adjacent projects cannot collide.
        public let deliveryID: UUID
        public var instructionIntentID: String?
        /// A second, bound instruction asks the lead for its durable campaign result.
        public var resultInstructionID: UUID?
        /// Result prompts are renewed after an interim answer. Retain earlier identities so a
        /// late, fully bound response can be acknowledged as stale rather than parking work.
        public var previousResultInstructionIDs: [UUID]?
        public var binding: ProjectLeadBinding?
        public var result: Result?
        public var status: Status
        public var detail: String?

        public init(projectID: ProjectID, deliveryID: UUID) {
            self.projectID = projectID
            self.deliveryID = deliveryID
            instructionIntentID = nil
            resultInstructionID = ProjectLeadCampaign.resultInstructionID(deliveryID: deliveryID)
            previousResultInstructionIDs = nil
            binding = nil
            result = nil
            status = .pending
            detail = nil
        }

        public var currentResultInstructionID: UUID {
            resultInstructionID ?? ProjectLeadCampaign.resultInstructionID(deliveryID: deliveryID)
        }

        public var supersededResultInstructionIDs: Set<UUID> {
            Set([ProjectLeadCampaign.resultInstructionID(deliveryID: deliveryID)]
                + (previousResultInstructionIDs ?? [])).subtracting([currentResultInstructionID])
        }

        /// Every native intent this delivery sent or will send to its bound lead. They are bound to
        /// that one lead: a copy at another lead could neither answer the result identity nor advance
        /// the campaign, so these texts never follow a lead change the way a user's message does.
        public var instructionIntentIDs: Set<String> {
            var ids: Set<String> = [deliveryID.uuidString, currentResultInstructionID.uuidString]
            ids.formUnion(supersededResultInstructionIDs.map(\.uuidString))
            if let instructionIntentID {
                ids.insert(instructionIntentID)
            }
            return ids
        }

        public mutating func renewResultInstructionID() {
            let current = currentResultInstructionID
            var previous = previousResultInstructionIDs ?? []
            if !previous.contains(current) {
                previous.append(current)
            }
            previousResultInstructionIDs = previous
            resultInstructionID = UUID()
        }
    }

    public let originalRequestID: UUID
    /// Durable user-authorized wording; chat retention may later trim the visible conversation.
    public let originalRequestText: String
    public let task: String
    public var deliveries: [Delivery]
    public var status: Status

    public var id: UUID {
        originalRequestID
    }

    public init(originalRequestID: UUID, originalRequestText: String, task: String, projectIDs: [ProjectID]) {
        self.originalRequestID = originalRequestID
        self.originalRequestText = originalRequestText
        self.task = task
        deliveries = projectIDs.enumerated().map { index, projectID in
            Delivery(projectID: projectID, deliveryID: Self.deliveryID(requestID: originalRequestID, index: index))
        }
        status = .active
    }

    public var currentDelivery: Delivery? {
        deliveries.first { $0.status == .pending || $0.status == .dispatched }
    }

    /// The unsettled delivery that sent `intentID`, if any. A parked delivery may still resume in the
    /// same thread, so it keeps its texts; a completed one no longer holds them.
    public func openDelivery(sending intentID: String) -> Delivery? {
        guard status != .completed else { return nil }
        return deliveries.first {
            $0.status != .completed && $0.result == nil && $0.instructionIntentIDs.contains(intentID)
        }
    }

    public static func resultInstructionID(deliveryID: UUID) -> UUID {
        Self.deliveryID(requestID: deliveryID, index: Int.max)
    }

    public static func deliveryID(requestID: UUID, index: Int) -> UUID {
        var bytes = Array(requestID.uuidString.utf8)
        bytes.append(contentsOf: Array("/project-lead-campaign/\(index)".utf8))
        var words = [UInt8](repeating: 0, count: 16)
        for (offset, byte) in bytes.enumerated() {
            words[offset % words.count] = words[offset % words.count] &+ byte &+ UInt8(truncatingIfNeeded: offset)
        }
        words[6] = (words[6] & 0x0F) | 0x50
        words[8] = (words[8] & 0x3F) | 0x80
        return UUID(uuid: (
            words[0], words[1], words[2], words[3], words[4], words[5], words[6], words[7],
            words[8], words[9], words[10], words[11], words[12], words[13], words[14], words[15],
        ))
    }
}
