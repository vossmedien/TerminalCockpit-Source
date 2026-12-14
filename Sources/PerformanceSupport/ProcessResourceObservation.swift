import Foundation

/// Input from existing bindings only. The caller must not create a runtime to collect it.
public struct ProcessResourceObservation: Equatable, Sendable {
    public struct Binding: Equatable, Sendable {
        public let id: String
        /// Include the native runtime generation and thread assignment when applicable.
        public let revision: String
        public let processIdentifier: Int32
        public let expectedStart: ProcessStartIdentity?
        public let ownerIDs: Set<String>

        public init(
            id: String, revision: String, processIdentifier: Int32,
            expectedStart: ProcessStartIdentity?, ownerIDs: Set<String>,
        ) {
            self.id = id
            self.revision = revision
            self.processIdentifier = processIdentifier
            self.expectedStart = expectedStart
            self.ownerIDs = ownerIDs
        }

        var root: ProcessResourceRoot {
            .init(processIdentifier: processIdentifier, expectedStart: expectedStart, ownerIDs: ownerIDs)
        }
    }

    public struct Source: Equatable, Sendable {
        public enum State: String, Sendable {
            case available
            /// Definite absence, not a failed discovery or an unsupported read port.
            case absent
            case unavailable
            case transitioning
        }

        public let id: String
        public let state: State
        public let observedAt: Date?

        public init(id: String, state: State, observedAt: Date?) {
            self.id = id
            self.state = state
            self.observedAt = observedAt
        }
    }

    public let owners: [ProcessResourceOwner]
    public let bindings: [Binding]
    public let sources: [Source]
    /// Sessions the persistent host reports as attached to a live renderer. They are shown but
    /// never candidates for harvesting; absence in older observations means "unknown", not "detached".
    public let attachedOwnerIDs: Set<String>

    public init(
        owners: [ProcessResourceOwner], bindings: [Binding], sources: [Source],
        attachedOwnerIDs: Set<String> = [],
    ) {
        self.owners = owners.sorted { $0.id < $1.id }
        self.bindings = bindings.sorted { $0.id < $1.id }
        self.sources = sources.sorted { $0.id < $1.id }
        self.attachedOwnerIDs = attachedOwnerIDs
    }

    /// Source observation times naturally advance on a fresh read; assignments must not.
    public func hasSameBindings(as other: Self) -> Bool {
        owners == other.owners && bindings == other.bindings && sources.count == other.sources.count
            && zip(sources, other.sources).allSatisfy { $0.id == $1.id && $0.state == $1.state }
    }

    var isValid: Bool {
        !bindings.isEmpty && !sources.isEmpty
            && Set(bindings.map(\.id)).count == bindings.count
            && bindings.allSatisfy { !$0.id.isEmpty && !$0.revision.isEmpty }
            && Set(sources.map(\.id)).count == sources.count
            && sources.allSatisfy { !$0.id.isEmpty }
    }
}
