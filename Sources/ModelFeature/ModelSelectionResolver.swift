import CodexAPI

public struct ModelSelection: Equatable, Sendable {
    public let model: CodexModelOption
    public let reasoningEffort: String

    public init(model: CodexModelOption, reasoningEffort: String) {
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

public enum ModelSelectionNotice: Equatable, Sendable {
    case exact
    case reasoningFallback(previous: String)
    case modelFallback(previous: String?)
}

public struct ModelSelectionResolution: Equatable, Sendable {
    public let selection: ModelSelection?
    public let notice: ModelSelectionNotice

    public init(selection: ModelSelection?, notice: ModelSelectionNotice) {
        self.selection = selection
        self.notice = notice
    }
}

public enum ModelSelectionResolver {
    public static func resolve(
        requestedModel: String?,
        requestedReasoning: String?,
        in catalog: ModelCatalogSnapshot,
    ) -> ModelSelectionResolution {
        let models = catalog.visibleModels
        guard !models.isEmpty else {
            return ModelSelectionResolution(selection: nil, notice: .modelFallback(previous: requestedModel))
        }
        guard let requestedModel,
              let model = models.first(where: { $0.model == requestedModel || $0.id == requestedModel })
        else {
            return fallback(previous: requestedModel, models: models)
        }
        let efforts = model.reasoningOptions.map(\.effort)
        if let requestedReasoning, efforts.contains(requestedReasoning) {
            return ModelSelectionResolution(
                selection: ModelSelection(model: model, reasoningEffort: requestedReasoning),
                notice: .exact,
            )
        }
        let effort = supportedDefault(for: model)
        let notice: ModelSelectionNotice = requestedReasoning.map(ModelSelectionNotice.reasoningFallback)
            ?? .exact
        return ModelSelectionResolution(
            selection: ModelSelection(model: model, reasoningEffort: effort),
            notice: notice,
        )
    }
}

private extension ModelSelectionResolver {
    static func fallback(
        previous: String?,
        models: [CodexModelOption],
    ) -> ModelSelectionResolution {
        let model = models.first(where: \.isDefault) ?? models[0]
        return ModelSelectionResolution(
            selection: ModelSelection(model: model, reasoningEffort: supportedDefault(for: model)),
            notice: .modelFallback(previous: previous),
        )
    }

    static func supportedDefault(for model: CodexModelOption) -> String {
        let efforts = model.reasoningOptions.map(\.effort)
        if efforts.contains(model.defaultReasoningEffort) {
            return model.defaultReasoningEffort
        }
        return efforts.first ?? model.defaultReasoningEffort
    }
}
