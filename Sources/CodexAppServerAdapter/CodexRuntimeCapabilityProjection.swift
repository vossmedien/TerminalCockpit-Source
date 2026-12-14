import CodexAPI
import CodexAppServerProtocol
import CodexRuntime
import Foundation

enum CodexRuntimeCapabilityProjection {
    static func snapshot(
        account: CodexAccountDescriptor, executable: URL, identity: CodexExecutableIdentity,
        report: CodexCapabilityReport,
    ) -> SessionRuntimeCapabilitySnapshot {
        .init(
            accountID: account.id, engineID: "codex-cli",
            executable: .init(
                path: executable.standardizedFileURL.path, device: identity.device, inode: identity.inode,
                size: identity.size, modificationTime: identity.modificationTime,
            ),
            cliVersion: report.cliVersion, capabilities: SessionRuntimeOperation.allCases.map {
                capability($0, report: report)
            },
        )
    }

    static func capability(
        _ operation: SessionRuntimeOperation, report: CodexCapabilityReport,
    ) -> SessionRuntimeCapability {
        if operation == .persistence {
            return .init(operation: operation, availability: .unknown, reason: .persistenceNeedsSessionEvidence)
        }
        guard report.source == .generatedSchema else {
            return .init(operation: operation, availability: .unknown, reason: .nativeSchemaUnavailable)
        }
        // Client request schemas alone cannot prove every server-initiated question/approval.
        if operation == .questions {
            let questionMethods: Set = [
                "item/tool/requestUserInput", "item/commandExecution/requestApproval",
                "item/fileChange/requestApproval", "item/permissions/requestApproval",
                "mcpServer/elicitation/request", "applyPatchApproval", "execCommandApproval",
            ]
            let methods = report.serverRequests.map {
                $0.source == .generatedSchema
                    ? $0.stableMethods.union($0.experimentalMethods).intersection(questionMethods).sorted() : []
            } ?? []
            return .init(
                operation: operation, availability: .unknown, reason: .nativeQuestionsUnverified,
                nativeMethods: methods,
            )
        }
        let methods: [String] = switch operation {
        case .resume: ["thread/resume"]
        case .fork: ["thread/fork"]
        case .steer: ["turn/steer"]
        case .modelChange: ["thread/settings/update", "thread/resume"]
        case .questions, .persistence: []
        }
        let statuses = methods.map { report.availability(of: $0) }
        let availability: SessionRuntimeCapabilityAvailability = if statuses.contains(.unsupported) {
            .unsupported
        } else if statuses.contains(.experimental) {
            .experimental
        } else {
            .supported
        }
        return .init(
            operation: operation, availability: availability,
            reason: availability == .unsupported ? .nativeMethodMissing : nil, nativeMethods: methods,
        )
    }
}
