import Foundation

/// Pure conversion of an already fetched /v1/language-models response into a native Codex catalog.
/// xAI does not advertise context limits here. Aliases may have different reasoning defaults.
public enum CodexXAIModelCatalog {
    public struct Contents: Sendable {
        public let data: Data
        public let defaultReasoningEffort: String?
    }

    public static func convert(_ response: Data, selectedModel: String) throws -> Contents {
        let decoded: Response
        do {
            decoded = try JSONDecoder().decode(Response.self, from: response)
        } catch {
            throw CodexXAISetupError.invalidCatalog
        }
        let models = decoded.models.filter {
            $0.inputModalities.contains("text") && $0.outputModalities.contains("text")
        }
        guard !models.isEmpty, Set(models.map(\.id)).count == models.count else {
            throw CodexXAISetupError.invalidCatalog
        }
        let entries = try models.enumerated().map { try entry($0.element, priority: $0.offset) }
        guard let selected = models.first(where: { $0.id == selectedModel }) else {
            throw CodexXAISetupError.modelUnavailable
        }
        let data = try JSONSerialization.data(withJSONObject: ["models": entries], options: [.sortedKeys])
        return Contents(data: data, defaultReasoningEffort: selected.capabilities?.defaultReasoningEffort)
    }

    private static func entry(_ model: Model, priority: Int) throws -> [String: Any] {
        let efforts = model.capabilities?.reasoningEffort ?? []
        guard isWireValue(model.id), efforts.allSatisfy(isWireValue),
              Set(efforts).count == efforts.count,
              model.capabilities?.defaultReasoningEffort.map({ efforts.contains($0) }) ?? true else {
            throw CodexXAISetupError.invalidCatalog
        }
        return [
            "slug": model.id,
            "display_name": model.id,
            "description": "xAI language model",
            "default_reasoning_level": model.capabilities?.defaultReasoningEffort.map { $0 as Any } ?? NSNull(),
            "supported_reasoning_levels": efforts.map { ["effort": $0, "description": $0] },
            // Local Codex shell/function tooling; no provider-hosted or freeform tools are advertised.
            "shell_type": "shell_command",
            "apply_patch_tool_type": NSNull(),
            "visibility": "list",
            "supported_in_api": true,
            "priority": priority,
            "availability_nux": NSNull(),
            "upgrade": NSNull(),
            "support_verbosity": false,
            "default_verbosity": NSNull(),
            "supports_reasoning_summaries": false,
            "supports_reasoning_summary_parameter": false,
            "default_reasoning_summary": "none",
            "truncation_policy": ["mode": "tokens", "limit": 10000],
            "experimental_supported_tools": [String](),
            "input_modalities": model.inputModalities.filter { ["text", "image", "audio"].contains($0) },
            "supports_search_tool": false,
            "supports_image_detail_original": false,
            "prefer_websockets": false,
            "include_skills_usage_instructions": false,
            "include_apps_usage_instructions": false,
        ]
    }

    private static func isWireValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256
            && value.unicodeScalars.allSatisfy { (33 ... 126).contains($0.value) }
    }
}

private extension CodexXAIModelCatalog {
    struct Response: Decodable {
        let models: [Model]
    }

    struct Model: Decodable {
        let id: String
        let inputModalities: [String]
        let outputModalities: [String]
        let capabilities: Capabilities?

        enum CodingKeys: String, CodingKey {
            case id, capabilities
            case inputModalities = "input_modalities"
            case outputModalities = "output_modalities"
        }
    }

    struct Capabilities: Decodable {
        let reasoningEffort: [String]
        let defaultReasoningEffort: String?

        enum CodingKeys: String, CodingKey {
            case reasoningEffort = "reasoning_effort"
            case defaultReasoningEffort = "default_reasoning_effort"
        }
    }
}

public enum CodexXAISetupError: LocalizedError, Equatable, Sendable {
    case invalidCatalog
    case modelUnavailable
    case credentialBinding

    public var errorDescription: String? {
        switch self {
        case .invalidCatalog:
            String(localized: "Der xAI-Sprachmodellkatalog ist ungültig oder enthält keine Textmodelle.", bundle: .main)
        case .modelUnavailable:
            String(
                localized: "Das gewählte xAI-Modell ist im geladenen Sprachmodellkatalog nicht verfügbar.",
                bundle: .main,
            )
        case .credentialBinding:
            String(localized: "Der xAI-Zugangsdaten-Aufruf ist nicht an das neue Profil gebunden.", bundle: .main)
        }
    }
}
