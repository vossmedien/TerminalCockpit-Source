import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import Observation

@MainActor @Observable
final class RuntimeCapabilitiesController {
    typealias Reader = @MainActor (AccountID) async throws -> SessionRuntimeCapabilitySnapshot?

    enum State {
        case idle, loading, unavailable
        case observed(SessionRuntimeCapabilitySnapshot)
    }

    private(set) var state: State = .idle
    @ObservationIgnored private var requestID = UUID()

    /// The view's task owns cancellation. Late results never cross an account selection boundary.
    func load(accountID: AccountID?, reader: Reader?) async {
        let revision = UUID()
        requestID = revision
        guard let accountID else { state = .idle; return }
        guard let reader else { state = .unavailable; return }
        state = .loading
        do {
            let snapshot = try await reader(accountID)
            guard requestID == revision, !Task.isCancelled else { return }
            guard let snapshot, snapshot.accountID == accountID else {
                state = .unavailable
                return
            }
            state = .observed(snapshot)
        } catch {
            guard requestID == revision, !Task.isCancelled else { return }
            state = .unavailable
        }
    }
}
