public struct ThreadStartParams: Codable, Equatable, Sendable {
    public let model: String?
    public let cwd: String?
    public let ephemeral: Bool?
    /// Built into the new thread's opening developer message (codex 0.159.2; it rejects a blank one).
    public let developerInstructions: String?
    public let approvalPolicy: String?
    public let sandbox: String?
    public let config: [String: JSONValue]?
    public let historyMode: String?

    public init(
        model: String? = nil, cwd: String? = nil, ephemeral: Bool? = nil, developerInstructions: String? = nil,
        approvalPolicy: String? = nil, sandbox: String? = nil, config: [String: JSONValue]? = nil,
        historyMode: String? = nil,
    ) {
        self.model = model
        self.cwd = cwd
        self.ephemeral = ephemeral
        self.developerInstructions = developerInstructions
        self.approvalPolicy = approvalPolicy
        self.sandbox = sandbox
        self.config = config
        self.historyMode = historyMode
    }
}
