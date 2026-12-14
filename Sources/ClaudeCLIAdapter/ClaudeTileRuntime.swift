import Foundation

/// What a tile's Claude runs right now, from the status line it last drew: model, effort and
/// Fast mode (Claude Code 2.1.285). Ultracode is not in it; it shows only on the screen.
public struct ClaudeTileRuntime: Equatable, Sendable {
    public let modelID: String
    public let modelName: String
    public let effort: String?
    public let fastMode: Bool

    public init(modelID: String, modelName: String, effort: String?, fastMode: Bool) {
        self.modelID = modelID
        self.modelName = modelName
        self.effort = effort
        self.fastMode = fastMode
    }

    static func parse(_ data: Data) -> Self? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = object["model"] as? [String: Any], let id = model["id"] as? String
        else { return nil }
        return Self(
            modelID: id, modelName: model["display_name"] as? String ?? id,
            effort: (object["effort"] as? [String: Any])?["level"] as? String,
            fastMode: object["fast_mode"] as? Bool ?? false,
        )
    }
}

public extension ClaudeUsageBridge {
    static func tileRuntime(forTile tile: UUID) -> ClaudeTileRuntime? {
        let url = directory.appending(path: "tile-\(tile.uuidString).json")
        return (try? Data(contentsOf: url)).flatMap(ClaudeTileRuntime.parse)
    }
}
