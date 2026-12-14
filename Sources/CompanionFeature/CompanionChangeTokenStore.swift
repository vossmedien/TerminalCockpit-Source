import Foundation

/// Where the bridge keeps the iPhone zone's change token between ticks and starts. The app keeps it
/// in its data protection keychain (TC#87); the default keeps it in memory for the bridge's life.
public struct CompanionChangeTokenStore: Sendable {
    public enum Stored: Equatable, Sendable {
        /// nil: none stored, the next read starts from the zone's beginning.
        case token(Data?)
        /// The store cannot say now; the tick reads nothing rather than everything again.
        case unavailable
    }

    public var load: @Sendable () async -> Stored
    public var save: @Sendable (Data?) -> Void

    public init(load: @escaping @Sendable () async -> Stored, save: @escaping @Sendable (Data?) -> Void) {
        self.load = load
        self.save = save
    }

    public static func memory() -> Self {
        let slot = Slot()
        return Self(load: { .token(slot.value) }, save: { slot.value = $0 })
    }

    private final class Slot: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Data?

        var value: Data? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
