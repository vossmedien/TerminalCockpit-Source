import CodexAPI
import Foundation
import Observation
import SessionFeature

@MainActor
final class ArchiveRecoveryOpenAction {
    private let action: (ProjectSessionReference) -> Void

    init(_ action: @escaping (ProjectSessionReference) -> Void) {
        self.action = action
    }

    func callAsFunction(_ reference: ProjectSessionReference) {
        action(reference)
    }
}

@MainActor
@Observable
final class ArchivedSessionRecoveryController {
    private(set) var inFlightSessionIDs: Set<CodexThreadKey> = []
    private(set) var catalogRetrySessionIDs: Set<CodexThreadKey> = []
    private(set) var notice: ProjectNotice?

    func state(for reference: ProjectSessionReference) -> ProjectSessionUnarchiveState {
        if inFlightSessionIDs.contains(reference.id) {
            return .running
        }
        if catalogRetrySessionIDs.contains(reference.id) {
            return .awaitingCatalogConfirmation
        }
        return .idle
    }

    @discardableResult
    func restore(
        _ reference: ProjectSessionReference,
        unarchive: @escaping @MainActor (ProjectSessionReference) async throws -> Void,
        refresh: @escaping @MainActor (CodexAccountDescriptor) async -> WorkspaceSessionAccountRefreshResult,
        openAfterConfirmation: ArchiveRecoveryOpenAction? = nil,
        presentNotice: @escaping @MainActor (ProjectNotice) -> Void,
    ) -> Task<Void, Never>? {
        let key = reference.id
        let retriesCatalogOnly = catalogRetrySessionIDs.contains(key)
        guard inFlightSessionIDs.insert(key).inserted else { return nil }

        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer { inFlightSessionIDs.remove(key) }
            await performRestore(
                reference,
                retriesCatalogOnly: retriesCatalogOnly,
                unarchive: unarchive,
                refresh: refresh,
                openAfterConfirmation: openAfterConfirmation,
                presentNotice: presentNotice,
            )
        }
    }
}

private extension ArchivedSessionRecoveryController {
    func performRestore(
        _ reference: ProjectSessionReference,
        retriesCatalogOnly: Bool,
        unarchive: @escaping @MainActor (ProjectSessionReference) async throws -> Void,
        refresh: @escaping @MainActor (CodexAccountDescriptor) async -> WorkspaceSessionAccountRefreshResult,
        openAfterConfirmation: ArchiveRecoveryOpenAction?,
        presentNotice: @escaping @MainActor (ProjectNotice) -> Void,
    ) async {
        if !retriesCatalogOnly {
            do {
                try await unarchive(reference)
                guard !Task.isCancelled else { return }
                catalogRetrySessionIDs.insert(reference.id)
            } catch is CancellationError {
                return
            } catch {
                await handleCommandFailure(
                    error,
                    reference: reference,
                    refresh: refresh,
                    openAfterConfirmation: openAfterConfirmation,
                    presentNotice: presentNotice,
                )
                return
            }
        }

        await confirmSuccessfulCommand(
            reference,
            refresh: refresh,
            openAfterConfirmation: openAfterConfirmation,
            presentNotice: presentNotice,
        )
    }

    func handleCommandFailure(
        _ error: Error,
        reference: ProjectSessionReference,
        refresh: @escaping @MainActor (CodexAccountDescriptor) async -> WorkspaceSessionAccountRefreshResult,
        openAfterConfirmation: ArchiveRecoveryOpenAction?,
        presentNotice: @escaping @MainActor (ProjectNotice) -> Void,
    ) async {
        guard !Task.isCancelled else { return }
        let refreshed = await refresh(reference.account)
        guard !Task.isCancelled else { return }
        let confirmed = refreshed.reference(for: reference.id)
        if refreshed.isFreshSuccess, let confirmed, !confirmed.archived {
            finishConfirmedRestore(
                original: reference,
                confirmed: confirmed,
                openAfterConfirmation: openAfterConfirmation,
                presentNotice: presentNotice,
            )
            return
        }
        if refreshed.isFreshSuccess, confirmed?.archived == true {
            catalogRetrySessionIDs.remove(reference.id)
            publish(
                ProjectNotice(
                    title: String(localized: "Sessionaktion fehlgeschlagen", bundle: .main),
                    message: error.localizedDescription,
                ),
                through: presentNotice,
            )
            return
        }
        catalogRetrySessionIDs.insert(reference.id)
        publishUnconfirmedNotice(
            reference,
            commandOutcomeKnown: false,
            through: presentNotice,
        )
    }

    func confirmSuccessfulCommand(
        _ reference: ProjectSessionReference,
        refresh: @escaping @MainActor (CodexAccountDescriptor) async -> WorkspaceSessionAccountRefreshResult,
        openAfterConfirmation: ArchiveRecoveryOpenAction?,
        presentNotice: @escaping @MainActor (ProjectNotice) -> Void,
    ) async {
        guard !Task.isCancelled else { return }
        let refreshed = await refresh(reference.account)
        guard !Task.isCancelled else { return }
        let confirmed = refreshed.reference(for: reference.id)
        if refreshed.isFreshSuccess, let confirmed, !confirmed.archived {
            finishConfirmedRestore(
                original: reference,
                confirmed: confirmed,
                openAfterConfirmation: openAfterConfirmation,
                presentNotice: presentNotice,
            )
            return
        }
        if refreshed.isFreshSuccess, confirmed?.archived == true {
            catalogRetrySessionIDs.remove(reference.id)
            publish(
                ProjectNotice(
                    title: String(localized: "Session weiterhin archiviert", bundle: .main),
                    message: String(
                        // swiftlint:disable:next line_length
                        localized: "Der Katalog bestätigt \(reference.title) weiterhin als archiviert. Die Wiederherstellung kann sicher erneut versucht werden.",
                        bundle: .main,
                    ),
                ),
                through: presentNotice,
            )
            return
        }
        catalogRetrySessionIDs.insert(reference.id)
        publishUnconfirmedNotice(
            reference,
            commandOutcomeKnown: true,
            through: presentNotice,
        )
    }

    func finishConfirmedRestore(
        original: ProjectSessionReference,
        confirmed: ProjectSessionReference,
        openAfterConfirmation: ArchiveRecoveryOpenAction?,
        presentNotice: @escaping @MainActor (ProjectNotice) -> Void,
    ) {
        catalogRetrySessionIDs.remove(original.id)
        publish(
            ProjectNotice(
                title: String(localized: "Session wiederhergestellt", bundle: .main),
                message: String(
                    localized: "\(original.title) kann wieder geöffnet werden.",
                    bundle: .main,
                ),
            ),
            through: presentNotice,
        )
        openAfterConfirmation?(confirmed)
    }

    func publishUnconfirmedNotice(
        _ reference: ProjectSessionReference,
        commandOutcomeKnown: Bool,
        through presentNotice: @escaping @MainActor (ProjectNotice) -> Void,
    ) {
        publish(
            ProjectNotice(
                title: commandOutcomeKnown
                    ? String(localized: "Wiederhergestellt · Katalog unbestätigt", bundle: .main)
                    : String(localized: "Wiederherstellungsstatus unklar", bundle: .main),
                message: commandOutcomeKnown
                    ? String(
                        // swiftlint:disable:next line_length
                        localized: "Codex hat \(reference.title) wiederhergestellt. Der Sessionkatalog konnte den aktiven Zustand noch nicht bestätigen. Lade ausschließlich diesen Account erneut.",
                        bundle: .main,
                    )
                    : String(
                        // swiftlint:disable:next line_length
                        localized: "Der Codex-Befehl und der Katalog konnten den Zustand von \(reference.title) nicht eindeutig bestätigen. Ein erneuter Versuch lädt zunächst nur den Katalog und führt keine weitere Wiederherstellung aus.",
                        bundle: .main,
                    ),
            ),
            through: presentNotice,
        )
    }

    func publish(
        _ notice: ProjectNotice,
        through presentNotice: @escaping @MainActor (ProjectNotice) -> Void,
    ) {
        self.notice = notice
        presentNotice(notice)
    }
}
