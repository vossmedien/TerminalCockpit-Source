import Foundation

/// Only capabilities actually reported for this canonical model, not inferred from its name or aliases.
public struct XAIModel: Equatable, Sendable {
    public let id: String
    public let aliases: [String]
    public let inputModalities: [String]
    public let outputModalities: [String]
    public let reasoningEfforts: [String]?
    public let defaultReasoningEffort: String?

    public init(
        id: String, aliases: [String], inputModalities: [String], outputModalities: [String],
        reasoningEfforts: [String]?, defaultReasoningEffort: String?,
    ) {
        self.id = id
        self.aliases = aliases
        self.inputModalities = inputModalities
        self.outputModalities = outputModalities
        self.reasoningEfforts = reasoningEfforts
        self.defaultReasoningEffort = defaultReasoningEffort
    }
}

/// Official text-model catalog; the inference key never goes to the management host.
public struct XAIModelsClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    static let maximumBytes = 256 * 1024
    private let credential: @Sendable () async -> String?
    private let transport: Transport

    public init(credential: (@Sendable () async -> String?)? = nil, transport: Transport? = nil) {
        self.credential = credential ?? { await ProviderBudgetKeyReader.read(.xAI) }
        self.transport = transport ?? XAITransport.live(maximumBytes: Self.maximumBytes)
    }

    public func read() async throws -> [XAIModel] {
        guard let key = await credential() else { throw ProviderBudgetError.credential("xAI") }
        guard let url = URL(string: "https://api.x.ai/v1/language-models") else {
            throw ProviderBudgetError.response("xAI")
        }
        let data = try await XAIRequest.read(
            url: url, key: key, provider: "xAI", maximumBytes: Self.maximumBytes, transport: transport,
        )
        return try Self.decode(data)
    }

    public static func decode(_ data: Data) throws -> [XAIModel] {
        do {
            guard data.count <= maximumBytes else { throw ProviderBudgetError.response("xAI") }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let catalog = try decoder.decode(XAILanguageCatalog.self, from: data)
            var identifiers = Set<String>()
            var result: [XAIModel] = []
            for model in catalog.models {
                guard model.object == "model", XAIRequest.isToken(model.id, maximum: 256),
                      identifiers.insert(model.id).inserted,
                      model.aliases.allSatisfy({ XAIRequest.isToken($0, maximum: 256) }) else {
                    throw ProviderBudgetError.response("xAI")
                }
                guard model.inputModalities.contains("text"), model.outputModalities.contains("text") else { continue }
                try result.append(model.observation())
            }
            return result
        } catch {
            // Never expose a decoding error's raw response or a provider's private error body.
            throw ProviderBudgetError.response("xAI")
        }
    }
}

private struct XAILanguageCatalog: Decodable {
    let models: [XAILanguageModel]
}

private struct XAILanguageModel: Decodable {
    struct Capabilities: Decodable {
        let reasoningEffort: [String]
        let defaultReasoningEffort: String?
    }

    let id: String
    let object: String
    let aliases: [String]
    let inputModalities: [String]
    let outputModalities: [String]
    let capabilities: Capabilities?

    func observation() throws -> XAIModel {
        if let capabilities {
            let efforts = capabilities.reasoningEffort
            guard efforts.allSatisfy({ XAIRequest.isToken($0, maximum: 32) }),
                  Set(efforts).count == efforts.count,
                  capabilities.defaultReasoningEffort.map({ efforts.contains($0) }) ?? true else {
                throw ProviderBudgetError.response("xAI")
            }
        }
        return XAIModel(
            id: id, aliases: aliases, inputModalities: inputModalities, outputModalities: outputModalities,
            reasoningEfforts: capabilities?.reasoningEffort,
            defaultReasoningEffort: capabilities?.defaultReasoningEffort,
        )
    }
}

enum XAIRequest {
    static func isToken(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximum && value.utf8.allSatisfy { (33 ... 126).contains($0) }
    }

    static func read(
        url: URL, key: String, provider: String, maximumBytes: Int, transport: XAIModelsClient.Transport,
    ) async throws -> Data {
        guard isToken(key, maximum: 4096) else { throw ProviderBudgetError.credential(provider) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw ProviderBudgetError.response(provider)
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == url else {
            throw ProviderBudgetError.response(provider)
        }
        if [401, 403].contains(http.statusCode) || (provider == "xAI" && http.statusCode == 400) {
            throw ProviderBudgetError.credential(provider)
        }
        guard http.statusCode == 200, data.count <= maximumBytes else {
            throw ProviderBudgetError.response(provider)
        }
        return data
    }
}
