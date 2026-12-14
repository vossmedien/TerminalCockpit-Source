import AutomationDomain
import Combine
import Foundation

public enum MailboxPresentationState: Equatable {
    case idle
    case loading
    case ready
    case accessDenied
    case unavailable
    case unsupportedAccount
    case failed
}

/// AppShell supplies these transitions. This feature never types into or starts a session itself.
public struct MailboxSelectionCallbacks {
    public let createWorkPackage: @MainActor (MailMessageSnapshot) -> Void
    public let scheduleSelection: @MainActor (MailMessageSnapshot) -> Void

    public init(
        createWorkPackage: @escaping @MainActor (MailMessageSnapshot) -> Void,
        scheduleSelection: @escaping @MainActor (MailMessageSnapshot) -> Void,
    ) {
        self.createWorkPackage = createWorkPackage
        self.scheduleSelection = scheduleSelection
    }
}

@MainActor public final class MailboxController: ObservableObject {
    @Published public private(set) var programs: [MailProgramDescriptor] = []
    @Published public private(set) var catalog: MailSourceCatalog?
    @Published public private(set) var results: [MailMessageSnapshot] = []
    @Published public private(set) var searchResult: MailSearchResult?
    @Published public private(set) var focusedMessage: MailMessageSnapshot?
    @Published public private(set) var state: MailboxPresentationState = .idle
    @Published public private(set) var statusDetail: String?
    @Published public var selectedSourceID: MailSourceID?
    @Published public var sender = ""
    @Published public var subject = ""
    @Published public var selectedAccountID: String?
    @Published public var selectedMailboxID: String?

    private let registry: MailboxSourceRegistry
    private let callbacks: MailboxSelectionCallbacks
    private var requestRevision = 0

    public init(registry: MailboxSourceRegistry, callbacks: MailboxSelectionCallbacks) {
        self.registry = registry
        self.callbacks = callbacks
    }

    public func loadPrograms() {
        let revision = nextRequest()
        Task {
            let available = await registry.programs()
            guard isCurrent(revision) else { return }
            programs = available
            guard selectedSourceID == nil else { return }
            selectedSourceID = available.first?.id
            await discoverSelectedSource(revision: revision)
        }
    }

    public func selectSource(_ id: MailSourceID?) {
        guard selectedSourceID != id else { return }
        selectedSourceID = id; catalog = nil; results = []; searchResult = nil; focusedMessage = nil
        selectedAccountID = nil; selectedMailboxID = nil
        statusDetail = nil
        let revision = nextRequest()
        Task { await discoverSelectedSource(revision: revision) }
    }

    public func search() {
        guard let sourceID = selectedSourceID else { return }
        state = .loading; results = []; searchResult = nil; focusedMessage = nil; statusDetail = nil
        let revision = nextRequest()
        let query = MailQuery(
            sender: sender,
            accountID: selectedAccountID,
            mailboxID: selectedMailboxID,
            subject: subject,
        )
        Task {
            do {
                let found = try await registry.searchResult(sourceID: sourceID, query: query)
                guard isCurrent(revision), selectedSourceID == sourceID else { return }
                searchResult = found
                results = found.messages
                state = .ready
            } catch { guard isCurrent(revision) else { return }; present(error) }
        }
    }

    public func selectAccount(_ id: String?) {
        guard selectedAccountID != id else { return }
        _ = nextRequest()
        selectedAccountID = id; selectedMailboxID = nil
        results = []; searchResult = nil; focusedMessage = nil; statusDetail = nil
        if catalog != nil {
            state = .ready
        }
    }

    public func selectMailbox(_ id: String?) {
        guard selectedMailboxID != id else { return }
        _ = nextRequest()
        selectedMailboxID = id
        results = []; searchResult = nil; focusedMessage = nil; statusDetail = nil
        if catalog != nil {
            state = .ready
        }
    }

    public func focus(_ message: MailMessageSnapshot) {
        guard let sourceID = selectedSourceID, message.reference.sourceID == sourceID else { return }
        state = .loading; focusedMessage = nil; statusDetail = nil
        let revision = nextRequest()
        Task {
            do {
                let focused = try await registry.message(sourceID: sourceID, reference: message.reference)
                guard isCurrent(revision), selectedSourceID == sourceID,
                      focused.reference == message.reference else { return }
                focusedMessage = focused
                state = .ready
            } catch { guard isCurrent(revision) else { return }; present(error) }
        }
    }

    public var canDispatchFocusedMessage: Bool {
        guard let message = focusedMessage, let sourceID = selectedSourceID else { return false }
        return message.reference.sourceID == sourceID && message.contentAvailability == .available
    }

    public func createWorkPackage(from message: MailMessageSnapshot) {
        guard canDispatchFocusedMessage, focusedMessage == message else { return }
        callbacks.createWorkPackage(message)
    }

    public func schedule(message: MailMessageSnapshot) {
        guard canDispatchFocusedMessage, focusedMessage == message else { return }
        callbacks.scheduleSelection(message)
    }

    private func discoverSelectedSource(revision: Int) async {
        guard let sourceID = selectedSourceID else { state = .idle; return }
        state = .loading; statusDetail = nil
        do {
            let source = try await registry.discover(sourceID: sourceID)
            guard isCurrent(revision), selectedSourceID == sourceID else { return }
            catalog = source
            state = .ready
        } catch { guard isCurrent(revision) else { return }; present(error) }
    }

    private func present(_ error: Error) {
        if let failure = error as? MailboxReadError {
            state = switch failure {
            case .accessDenied: .accessDenied
            case .unsupportedAccount: .unsupportedAccount
            case .unavailable, .timedOut: .unavailable
            default: .failed
            }
        } else {
            state = .failed
        }
        statusDetail = detail(for: error)
    }

    private func detail(for error: Error) -> String? {
        if error as? MailboxReadError == .timedOut {
            return "Die Suche hat zu lange gedauert. Wähle ein Konto und ein Postfach, um sie einzugrenzen."
        }
        return switch state {
        case .accessDenied:
            """
            Erlaube Terminal Cockpit unter Systemeinstellungen > Datenschutz & Sicherheit > \
            Automation den Zugriff auf Mail.
            """
        case .unavailable:
            """
            Öffne Apple Mail und prüfe, ob die konfigurierte Quelle weiterhin verfügbar \
            ist.
            """
        case .unsupportedAccount:
            """
            Wähle ein Konto aus der aktuellen Mailquellenliste oder aktualisiere \
            die Quelle.
            """
        case .failed:
            """
            Die Mailquelle lieferte keine verwendbare Antwort. Aktualisiere die Quelle und \
            versuche es erneut.
            """
        default: nil
        }
    }

    private func nextRequest() -> Int {
        requestRevision += 1; return requestRevision
    }

    private func isCurrent(_ revision: Int) -> Bool {
        requestRevision == revision
    }
}
