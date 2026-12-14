import Foundation

/// The Cockpit's `model_auto_compact_token_limit` for Codex lead and worker threads, applied wherever
/// such a thread is started or configured anew: `thread/start`, account transfer, Claude-to-Codex
/// handoff and the coordination resume. Codex clamps the value to 90 % of the model's context window
/// (codex-rs `ModelInfo::auto_compact_token_limit`, verified in rust-v0.163.0, the installed CLI).
public enum CodexCompactionLimit {
    public static let configurationKey = "model_auto_compact_token_limit"
    /// Codex leads carry far more context than Claude leads (docs/evals/TOKEN_USAGE_BY_MODEL_2026-10.md,
    /// „Lead-Kontext“ 19.10.2026: P90 305k per request, Codex's own compaction at a median of 286k) and
    /// get no lead state injected after a compaction. 320k sits just above both, so it caps the outliers
    /// (max 653k) without compacting the usual lead more often than Codex already does.
    public static let lead = 320_000
    /// Workers keep the Cockpit's worker value, below the 450k clamp of Sol's 500k window.
    public static let worker = 400_000

    /// `configuration` (a JSON object of config overrides) with the limit set; unchanged without one.
    public static func applying(_ limit: Int?, to configuration: Data) throws -> Data {
        guard let limit, limit > 0 else { return configuration }
        guard var object = try JSONSerialization.jsonObject(with: configuration) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        object[configurationKey] = limit
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}
