import Foundation

public enum CodexDeepSeekProfileSetup {
    /// Writes only a new profile. Existing Codex configuration is never merged or overwritten.
    public static func configure(
        _ profile: CodexRuntimeProfile, profileID: UUID, credentialExecutable: URL,
    ) throws {
        try profile.prepare()
        let manager = FileManager.default
        let config = profile.homeDirectory.appending(path: "config.toml")
        let catalog = profile.homeDirectory.appending(path: "deepseek-models.json")
        guard !manager.fileExists(atPath: config.path), !manager.fileExists(atPath: catalog.path),
              !manager.fileExists(atPath: profile.homeDirectory.appending(path: "auth.json").path) else {
            throw CodexProviderSetupError.profileNotEmpty
        }
        guard credentialExecutable.isFileURL, manager.isExecutableFile(atPath: credentialExecutable.path) else {
            throw CodexProviderSetupError.helperUnavailable
        }
        guard let source = Bundle.module.url(forResource: "deepseek-models", withExtension: "json") else {
            throw CodexProviderSetupError.catalogUnavailable
        }
        try Data(contentsOf: source).write(to: catalog, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: catalog.path)
        try Data(configuration(
            profileID: profileID, catalog: catalog, credentialExecutable: credentialExecutable,
        ).utf8).write(to: config, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
    }

    /// Narrow recovery for profiles created before the usage-source metadata existed.
    public static func isGeneratedProfile(
        _ profile: CodexRuntimeProfile, profileID: UUID, credentialExecutable: URL,
    ) -> Bool {
        let config = profile.homeDirectory.appending(path: "config.toml")
        guard let actual = try? String(contentsOf: config, encoding: .utf8) else { return false }
        let expected = configuration(
            profileID: profileID, catalog: profile.homeDirectory.appending(path: "deepseek-models.json"),
            credentialExecutable: credentialExecutable,
        )
        let original = expected.replacingOccurrences(
            of: "model_reasoning_effort = \"high\"", with: "model_reasoning_effort = \"low\"",
        )
        return [expected, original].contains { prefix in
            guard actual.hasPrefix(prefix) else { return false }
            return onlyNativeTrustEntries(String(actual.dropFirst(prefix.count)))
        }
    }

    private static func onlyNativeTrustEntries(_ suffix: String) -> Bool {
        var hasProjectTable = false
        for line in suffix.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            if line.range(of: #"^\[projects\."(?:[^"\\]|\\.)+"\]$"#, options: .regularExpression) != nil {
                hasProjectTable = true
            } else if !hasProjectTable || !["trust_level = \"trusted\"", "trust_level = \"untrusted\""].contains(line) {
                return false
            }
        }
        return true
    }

    private static func configuration(profileID: UUID, catalog: URL, credentialExecutable: URL) -> String {
        """
        # DeepSeek native Codex provider; documentation snapshot 2026-09-20.
        # https://api-docs.deepseek.com/quick_start/agent_integrations/codex/
        # Credentials remain in the local macOS Keychain and are read by Codex's auth command.
        model_provider = "deepseek"
        model = "deepseek-flash"
        model_reasoning_effort = "high"
        model_catalog_json = \(CodexRuntimeProfile.configString(catalog.path))
        web_search = "disabled"

        [model_providers.deepseek]
        name = "DeepSeek"
        base_url = "https://api.deepseek.com"
        wire_api = "responses"
        request_max_retries = 0
        stream_max_retries = 0
        supports_websockets = false

        [model_providers.deepseek.auth]
        command = \(CodexRuntimeProfile.configString(credentialExecutable.path))
        args = ["--provider-credential", "\(profileID.uuidString)"]
        timeout_ms = 5000
        refresh_interval_ms = 0

        """
    }
}
