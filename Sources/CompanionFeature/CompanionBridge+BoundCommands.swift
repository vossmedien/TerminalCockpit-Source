import CompanionAPI
import Foundation

extension CompanionBridge {
    /// The optional host consumer must explicitly support exact bindings; legacy routing never substitutes.
    func boundExecutor(
        _ execute: @escaping CompanionCommandExecutor, executeBound: CompanionCommandExecutor?,
    ) -> CompanionCommandExecutor {
        { command in
            if command.targetBinding != nil || command.action.requiresBinding {
                guard let executeBound else { return .notPermitted }
                return await executeBound(command)
            }
            return await execute(command)
        }
    }
}
