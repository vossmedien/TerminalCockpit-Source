import Foundation

/// The register's side of the coordinator strategy (TC#42, ADR 0040 Nachtrag 2026-11-09).
public extension OrchestrationSettings {
    /// Whether the coordinator and new leads take their model from the register: automatic choice on
    /// Claude (TC#42). The configured model is then the fallback, its effort stays.
    var followsModelRegister: Bool {
        modelStrategy.kind == .automatic && modelStrategy.selection?.effectiveProvider == .claudeCode
    }

    /// Moves a fixed Claude strategy to the register, once (TC#42): an untouched default cannot be told
    /// from an explicit choice, so every fixed Claude model moves and the marker keeps a later fixed
    /// choice fixed. Other providers stay. Returns whether the settings changed.
    mutating func adoptRegisterModelChoice() -> Bool {
        guard registerModelChoiceAdopted != true else { return false }
        registerModelChoiceAdopted = true
        if modelStrategy.kind == .fixed, modelStrategy.selection?.effectiveProvider == .claudeCode {
            modelStrategy.kind = .automatic
        }
        return true
    }
}
