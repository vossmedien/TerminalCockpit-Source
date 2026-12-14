import CockpitInboxFeature
import CompanionAPI
import Foundation
import Observation
import ReleaseChannelFeature

/// Root injects existing native history readers, authorized SessionSummaryGenerating and cancel.
@MainActor
@Observable
final class CockpitHistorySummaryController {
    typealias Source = CockpitSessionHistoryItem.Source
    typealias Capture = @MainActor (UUID, [Source]) async throws -> CockpitHistorySummarySnapshot
    typealias Generate = @MainActor (UUID, CockpitHistorySummarySnapshot, CompanionSummaryTarget) async throws
        -> Generated
    typealias Cancel = @MainActor (UUID) async -> Void

    struct Generated: Sendable {
        let markdown: String
        let model: String
    }

    struct Result: Sendable {
        let requestID: UUID
        let snapshot: CockpitHistorySummarySnapshot
        let target: CompanionSummaryTarget
        let model: String
        let createdAt: Date
        let markdown: String
    }

    enum Phase: Equatable { case idle, capturing, generating, cancelling }
    private(set) var phase: Phase = .idle
    private(set) var result: Result?
    private(set) var notice: String?
    private(set) var requestID: UUID?
    var isBusy: Bool {
        phase != .idle
    }

    @ObservationIgnored private let capture: Capture
    @ObservationIgnored private let generate: Generate
    @ObservationIgnored private let cancelGeneration: Cancel
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cancellation: Task<Void, Never>?

    init(capture: @escaping Capture, generate: @escaping Generate, cancel: @escaping Cancel) {
        self.capture = capture
        self.generate = generate
        cancelGeneration = cancel
    }

    func start(sources: [Source], target: CompanionSummaryTarget) throws {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard !isBusy else { throw CockpitHistorySummaryError.alreadyRunning }
        guard sources.contains(where: { $0.binding != nil }) else { throw CockpitHistorySummaryError.noHistory }
        let id = UUID()
        requestID = id
        notice = nil
        phase = .capturing
        task = Task { [self] in
            do {
                let snapshot = try await capture(id, sources)
                try Task.checkCancellation()
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                guard snapshot.matches(sources) else { throw CockpitHistorySummaryError.invalidCapture }
                guard snapshot.messageCount > 0 else { throw CockpitHistorySummaryError.noHistory }
                phase = .generating
                let generated = try await generate(id, snapshot, target)
                try Task.checkCancellation()
                let text = generated.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, text.count <= 16000, !generated.model.isEmpty else {
                    throw CockpitHistorySummaryError.invalidResponse
                }
                guard requestID == id else { return }
                result = Result(
                    requestID: id, snapshot: snapshot, target: target, model: generated.model,
                    createdAt: Date(), markdown: text,
                )
            } catch {
                if requestID == id {
                    notice = Task.isCancelled ? "Generierung abgebrochen." : SummaryError.message(error)
                }
            }
            finishWork(id)
        }
    }

    func cancel() {
        guard let id = requestID, task != nil, cancellation == nil else { return }
        phase = .cancelling
        task?.cancel()
        cancellation = Task { [self] in
            await cancelGeneration(id)
            guard requestID == id else { return }
            cancellation = nil
            if task == nil {
                finishWork(id)
            }
        }
    }

    private func finishWork(_ id: UUID) {
        guard requestID == id else { return }
        task = nil
        guard cancellation == nil else { return }
        phase = .idle
        requestID = nil
    }
}
