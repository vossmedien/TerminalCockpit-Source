import CoreDomain
import Foundation
import OrchestrationFeature

extension OrchestratorAction {
    func requestedPermissions(preserving current: SessionPermissionConfiguration) throws
        -> SessionPermissionConfiguration {
        let sandbox = sandboxMode.flatMap(CodexSandboxMode.init(rawValue:))
        let approval = approvalPolicy.flatMap(CodexApprovalPolicy.init(rawValue:))
        guard sandboxMode == nil || sandbox != nil, approvalPolicy == nil || approval != nil else {
            throw NativeControlError(String(localized: "Unbekannte Berechtigung; nichts umgestellt.", bundle: .main))
        }
        return .init(sandboxMode: sandbox ?? current.sandboxMode, approvalPolicy: approval ?? current.approvalPolicy)
    }
}
