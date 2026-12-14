public struct AppServerClientInfo: Codable, Equatable, Sendable {
    public let name: String
    public let title: String?
    public let version: String

    public init(name: String, title: String? = nil, version: String) {
        self.name = name
        self.title = title
        self.version = version
    }
}

public struct InitializeCapabilities: Codable, Equatable, Sendable {
    public let experimentalApi: Bool
    public let requestAttestation: Bool
    public let mcpServerOpenaiFormElicitation: Bool?
    public let optOutNotificationMethods: [String]?

    public init(
        experimentalApi: Bool = false,
        requestAttestation: Bool = false,
        mcpServerOpenaiFormElicitation: Bool? = nil,
        optOutNotificationMethods: [String]? = nil,
    ) {
        self.experimentalApi = experimentalApi
        self.requestAttestation = requestAttestation
        self.mcpServerOpenaiFormElicitation = mcpServerOpenaiFormElicitation
        self.optOutNotificationMethods = optOutNotificationMethods
    }
}

public struct InitializeParams: Codable, Equatable, Sendable {
    public let clientInfo: AppServerClientInfo
    public let capabilities: InitializeCapabilities?

    public init(clientInfo: AppServerClientInfo, capabilities: InitializeCapabilities? = nil) {
        self.clientInfo = clientInfo
        self.capabilities = capabilities
    }
}

public struct InitializeResult: Codable, Equatable, Sendable {
    public let userAgent: String
    public let codexHome: String
    public let platformFamily: String
    public let platformOs: String
}
