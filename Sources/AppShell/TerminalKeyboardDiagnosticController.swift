import Foundation
import MacIntegration
import Observation
import TerminalAPI
import TerminalSwiftTermAdapter

/// Composition for the single owned, goalless E2E fixture; never arms a customer session.
@MainActor
@Observable
final class TerminalKeyboardDiagnosticController {
    static let fixtureID = UUID(uuidString: "7B2785B9-D278-41D7-9E0B-C758F32FD090")
    private let sessionID: UUID
    @ObservationIgnored private weak var terminal: SwiftTermSession?
    private(set) var snapshot: TerminalKeyboardFocusSnapshot?
    private(set) var isArmed = false
    private(set) var isWriting = false
    private(set) var exportError: String?

    init?(sessionID: UUID, terminal: any TerminalSession) {
        guard sessionID == Self.fixtureID, let terminal = terminal as? SwiftTermSession else { return nil }
        self.sessionID = sessionID
        self.terminal = terminal
    }

    func arm() {
        snapshot = nil
        exportError = nil
        isArmed = terminal?.setDiagnosticKeyboardFocusProbe(sessionID: sessionID, enabled: true) == true
    }

    func stop() {
        terminal?.recordDiagnosticKeyboardFocusCheckpoint()
        snapshot = terminal?.diagnosticKeyboardFocusSnapshot
        terminal?.setDiagnosticKeyboardFocusProbe(sessionID: sessionID, enabled: false)
        isArmed = false
    }

    func write(to destination: URL) async {
        guard let snapshot, !isWriting else { return }
        isWriting = true
        defer { isWriting = false }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let bundle = Export(
                build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                capturedAt: Date(), snapshot: snapshot,
            )
            try await LocalDiagnosticFileWriter().write(encoder.encode(bundle), to: destination)
            exportError = nil
        } catch {
            exportError = error.localizedDescription
        }
    }

    private struct Export: Encodable {
        let build: String?
        let capturedAt: Date
        let snapshot: TerminalKeyboardFocusSnapshot
    }
}
