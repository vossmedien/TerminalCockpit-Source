public enum CodexSolContextWindow {
    public static func limit(for model: String?) -> Int? {
        guard let model = model?.lowercased(), model.hasPrefix("gpt-"), model.hasSuffix("-sol") else {
            return nil
        }
        return 500_000
    }
}
