import OrchestrationFeature

extension OrchestrationRuntimeRouter: OrchestrationProcessResourceReading {
    public func existingProcessBindings() async -> OrchestrationProcessBindings {
        guard let reader = codex as? any OrchestrationProcessResourceReading else {
            return .init(sourceAvailable: false)
        }
        // CLI and Claude processes are observed through their existing terminal bindings.
        return await reader.existingProcessBindings()
    }
}
