import Foundation

public enum CodexXAIProfileSetup {
    /// Only prepares a new managed profile. No key reads, HTTP, native socket or existing config writes.
    /// The composition root supplies the credential executable from the same installed app.
    public static func configure(
        _ profile: CodexRuntimeProfile, profileID: UUID, credentialExecutable: URL,
        credentialArguments: [String], selectedModel: String, languageModelsJSON: Data,
    ) throws {
        let catalog = try CodexXAIModelCatalog.convert(languageModelsJSON, selectedModel: selectedModel)
        try validateNewProfile(profile)
        guard credentialExecutable.isFileURL,
              FileManager.default.isExecutableFile(atPath: credentialExecutable.path) else {
            throw CodexProviderSetupError.helperUnavailable
        }
        guard credentialArguments == ["--xai-credential", profileID.uuidString] else {
            throw CodexXAISetupError.credentialBinding
        }
        try profile.prepare()
        let catalogURL = profile.homeDirectory.appending(path: "xai-models.json")
        let configURL = profile.homeDirectory.appending(path: "config.toml")
        let config = configuration(
            selectedModel: selectedModel, effort: catalog.defaultReasoningEffort, catalog: catalogURL,
            credentialExecutable: credentialExecutable, credentialArguments: credentialArguments,
        )
        try catalog.data.write(to: catalogURL, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: catalogURL.path)
        try Data(config.utf8).write(to: configURL, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    private static func validateNewProfile(_ profile: CodexRuntimeProfile) throws {
        guard profile.homeOwnership == .managed else { throw CodexProviderSetupError.profileNotEmpty }
        for directory in [profile.homeDirectory, profile.sqliteDirectory, profile.logDirectory] {
            try profile.validateCanonical(directory, error: .unsafeDirectoryLink(directory))
            if FileManager.default.fileExists(atPath: directory.path),
               try !(FileManager.default.contentsOfDirectory(atPath: directory.path)).isEmpty {
                throw CodexProviderSetupError.profileNotEmpty
            }
        }
    }

    private static func configuration(
        selectedModel: String, effort: String?, catalog: URL,
        credentialExecutable: URL, credentialArguments: [String],
    ) -> String {
        let reasoning = effort.map { "model_reasoning_effort = \(CodexRuntimeProfile.configString($0))\n" } ?? ""
        let arguments = credentialArguments.map(CodexRuntimeProfile.configString).joined(separator: ", ")
        return """
        # xAI native Codex Responses provider. Credentials are read by the signed app's auth command.
        # https://docs.x.ai/developers/rest-api-reference/inference/models
        model_provider = "xai"
        model = \(CodexRuntimeProfile.configString(selectedModel))
        \(reasoning)model_catalog_json = \(CodexRuntimeProfile.configString(catalog.path))
        web_search = "disabled"

        [model_providers.xai]
        name = "xAI"
        base_url = "https://api.x.ai/v1"
        wire_api = "responses"
        request_max_retries = 0
        stream_max_retries = 0
        supports_websockets = false

        [model_providers.xai.auth]
        command = \(CodexRuntimeProfile.configString(credentialExecutable.path))
        args = [\(arguments)]
        timeout_ms = 5000
        refresh_interval_ms = 0

        """
    }
}
