import Foundation

/// One model Claude Code accepts with `--model`.
public struct ClaudeModelOption: Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let isDefault: Bool

    public init(id: String, title: String, detail: String = "", isDefault: Bool = false) {
        self.id = id
        self.title = title
        self.detail = detail
        self.isDefault = isDefault
    }
}

/// The models a Claude account offers: a maintained base list, merged with what Claude Code
/// cached for the account's subscription in `.claude.json` (`additionalModelOptionsCache`, e.g.
/// Fable with 1M context, and `orgModelDefaultCache`). The CLI's own list is not readable.
public enum ClaudeModelOptions {
    public static let defaultModel = "claude-opus-5-5"
    /// Current IDs of the CLI's aliases; `sonnet` resolves to Sonnet 5.5.
    public static let base: [ClaudeModelOption] = [
        .init(id: defaultModel, title: "Opus 5.5", isDefault: true),
        .init(id: "claude-sonnet-5-5", title: "Sonnet 5.5"),
        .init(id: "claude-fable-5-2", title: "Fable 5.2"),
        .init(id: "claude-fable-5-1", title: "Fable 5.1"),
        .init(id: "claude-haiku-5-5", title: "Haiku 5.5"),
        // Claude Code's alias: Opus in plan mode, Sonnet in execution (code.claude.com/docs/en/model-config).
        .init(id: "opusplan", title: "Opus Plan", detail: "Opus plant, Sonnet setzt um"),
    ]
    /// IDs earlier versions offered: tiles and settings on them stay valid, pickers no longer list them.
    static let retired: Set<String> = ["claude-sonnet-5", "claude-haiku-4-5-20251001"]
    private static let wideContext = "[1m]"

    /// Reads the account's `.claude.json` (the local login's in the home folder); a missing or
    /// malformed file leaves the base list.
    public static func read(
        configurationDirectory: URL?, home: URL = FileManager.default.homeDirectoryForCurrentUser,
    ) -> [ClaudeModelOption] {
        let file = (configurationDirectory ?? home).appendingPathComponent(".claude.json")
        return (try? Data(contentsOf: file)).map(merged) ?? base
    }

    /// A cached option replaces the base model it extends (its ID without `[1m]`) and keeps its
    /// own value, which `--model` accepts as is; other cached options follow the base list.
    public static func merged(_ data: Data) -> [ClaudeModelOption] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return base }
        var models = base
        for entry in root["additionalModelOptionsCache"] as? [[String: Any]] ?? [] {
            guard let option = cachedOption(entry) else { continue }
            if let index = models.firstIndex(where: { $0.id == baseID(option.id) || $0.id == option.id }) {
                models[index] = option
            } else {
                models.append(option)
            }
        }
        guard let preferred = organizationDefault(root["orgModelDefaultCache"]),
              models.contains(where: { $0.id == preferred || baseID($0.id) == preferred }) else { return models }
        return models.map { model in
            ClaudeModelOption(
                id: model.id, title: model.title, detail: model.detail,
                isDefault: model.id == preferred || baseID(model.id) == preferred,
            )
        }
    }

    /// Whether the ID is a base or retired model, with or without the 1M context suffix.
    public static func isKnown(_ id: String) -> Bool {
        retired.contains(baseID(id)) || base.contains { $0.id == baseID(id) }
    }

    /// "Opus 5.5" for listed models, "Sonnet 5" for `claude-sonnet-5`; other names stay as they are.
    public static func title(for id: String) -> String {
        if let listed = base.first(where: { $0.id == id }) {
            return listed.title
        }
        let wide = id.hasSuffix(wideContext)
        let parts = baseID(id).split(separator: "-").map(String.init)
        guard parts.count >= 2, parts[0] == "claude" else { return id }
        let version = parts.dropFirst(2).filter { $0.count < 8 }.joined(separator: ".")
        let name = [parts[1].capitalized, version].filter { !$0.isEmpty }.joined(separator: " ")
        return wide ? name + " · 1M" : name
    }

    static func baseID(_ id: String) -> String {
        id.hasSuffix(wideContext) ? String(id.dropLast(wideContext.count)) : id
    }

    /// The title names the model: the description's head only when it is the label with a
    /// version ("Fable 5.1" for "Fable"), otherwise the name the ID spells or the label. The
    /// description, whole or after that head, becomes the detail.
    private static func cachedOption(_ entry: [String: Any]) -> ClaudeModelOption? {
        guard let id = (entry["value"] as? String)?.trimmingCharacters(in: .whitespaces), !id.isEmpty,
              !id.contains(where: \.isWhitespace)
        else { return nil }
        let label = (entry["label"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let description = (entry["description"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        var parts = description.components(separatedBy: " · ")
        let named = parts.count > 1 && namesModel(parts[0], label: label)
        let spelled = title(for: id)
        let name = named ? parts.removeFirst() : spelled != id ? spelled : label.isEmpty ? id : label
        let title = id.hasSuffix(wideContext) && !name.hasSuffix("1M") ? name + " · 1M" : name
        return ClaudeModelOption(id: id, title: title, detail: parts.joined(separator: " · "))
    }

    /// "Fable 5.1" names the model labelled "Fable"; "Opus 4.1 for complex tasks" is a phrase.
    private static func namesModel(_ head: String, label: String) -> Bool {
        guard !label.isEmpty, head.hasPrefix(label) else { return false }
        let rest = head.dropFirst(label.count)
        return rest.isEmpty || rest.first == " " && !rest.dropFirst().contains(" ")
    }

    private static func organizationDefault(_ value: Any?) -> String? {
        let object = value as? [String: Any]
        let model = value as? String ?? object?["value"] as? String ?? object?["model"] as? String
        return model.flatMap { $0.isEmpty ? nil : $0 }
    }
}
