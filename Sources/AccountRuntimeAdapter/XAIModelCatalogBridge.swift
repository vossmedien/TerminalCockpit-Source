import CodexAPI
import Foundation

/// Converts supplied language-model observations only; no account, credential or network access.
enum XAIModelCatalogBridge {
    static func options(_ models: [XAIModel]) -> [CodexModelOption] {
        textModels(models).map { model in
            CodexModelOption(
                id: model.id, model: model.id, displayName: model.id, description: "xAI language model",
                hidden: false, isDefault: false,
                // The existing picker ABI requires a String. Empty means no observed default.
                defaultReasoningEffort: model.defaultReasoningEffort ?? "",
                reasoningOptions: (model.reasoningEfforts ?? []).map { .init(effort: $0, description: $0) },
            )
        }
    }

    /// Provider-shaped input for existing CodexXAIProfileSetup/CodexXAIModelCatalog validation.
    /// Preserve nil capabilities instead of inventing defaults from model names or aliases.
    static func setupCatalog(_ models: [XAIModel]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Catalog(models: textModels(models).map(Model.init)))
    }

    static func contains(_ modelID: String, in models: [XAIModel]) -> Bool {
        textModels(models).contains { $0.id == modelID }
    }

    private static func textModels(_ models: [XAIModel]) -> [XAIModel] {
        models.filter { $0.inputModalities.contains("text") && $0.outputModalities.contains("text") }
    }
}

private extension XAIModelCatalogBridge {
    struct Catalog: Encodable {
        let models: [Model]
    }

    struct Model: Encodable {
        let id: String
        let inputModalities: [String]
        let outputModalities: [String]
        let capabilities: Capabilities?

        init(_ value: XAIModel) {
            id = value.id
            inputModalities = value.inputModalities
            outputModalities = value.outputModalities
            capabilities = value.reasoningEfforts.map {
                .init(reasoningEffort: $0, defaultReasoningEffort: value.defaultReasoningEffort)
            }
        }

        enum CodingKeys: String, CodingKey {
            case id, capabilities
            case inputModalities = "input_modalities"
            case outputModalities = "output_modalities"
        }
    }

    struct Capabilities: Encodable {
        let reasoningEffort: [String]
        let defaultReasoningEffort: String?

        enum CodingKeys: String, CodingKey {
            case reasoningEffort = "reasoning_effort"
            case defaultReasoningEffort = "default_reasoning_effort"
        }
    }
}
