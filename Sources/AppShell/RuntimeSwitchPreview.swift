import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

enum RuntimeSwitchPreviewMode: Equatable, Sendable {
    case independentCopy, boundedHandoff, nativeHistory

    @MainActor static func resolve(
        request: PendingSessionHandoff, target: SessionRuntimeTarget, options: RuntimeSwitchOptions,
    ) -> Self {
        if options.copiesToNewSession {
            return .independentCopy
        }
        let kind = RuntimeSwitchKind(from: request.runtimeTarget, to: target)
        if kind == .model || kind == .none {
            return .nativeHistory
        }
        if request.current.isClaudeSession || target.provider == .claude || options.startsNewSession {
            return .boundedHandoff
        }
        return .nativeHistory
    }
}

/// What was actually read, bound to the selected operation, source identity and target settings.
struct RuntimeSwitchPreview: Equatable, Sendable {
    let sourceBinding: RuntimeSwitchSourceBinding
    var sourcePath: String {
        sourceBinding.path
    }

    let target: SessionRuntimeTarget
    let mode: RuntimeSwitchPreviewMode
    let context: CodexHandoffContext
    let validationContext: CodexHandoffContext?
    let nativeGoal: CodexThreadGoalSnapshot?
    let claudeRevision: String?
    let archive: ClaudeHandoffArchive.Result?
    let archivePath: String
    let observedPlan: String?
    let pendingQuestion: String?
    let capturedAt: Date

    func matches(_ source: WorkspaceSession, target: SessionRuntimeTarget, pendingQuestion: String?) -> Bool {
        sourceBinding == RuntimeSwitchSourceBinding(source) && self.target == target
            && self.pendingQuestion == pendingQuestion
    }
}

enum RuntimeSwitchPreviewError: LocalizedError {
    case sourceChanged
    case sourceNotCurrent

    var errorDescription: String? {
        switch self {
        case .sourceChanged: String(
                localized: "Der Quellverlauf oder das Ziel hat sich geändert. Öffne die Kontextvorschau erneut.",
                bundle: .main,
            )
        case .sourceNotCurrent: String(
                localized: """
                Öffne die ausgewählte gespeicherte Session zuerst in einer Kachel, \
                dann ihre Kontextvorschau.
                """,
                bundle: .main,
            )
        }
    }
}
