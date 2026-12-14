import Foundation

public extension OrchestrationSettings {
    var followsModelRegister: Bool {
        modelStrategy.kind == .automatic && modelStrategy.selection?.effectiveProvider == .claudeCode
    }

    mutating func adoptRegisterModelChoice() -> Bool {
        guard registerModelChoiceAdopted != true else { return false }
        registerModelChoiceAdopted = true
        if modelStrategy.kind == .fixed, modelStrategy.selection?.effectiveProvider == .claudeCode {
            modelStrategy.kind = .automatic
        }
        return true
    }
}
