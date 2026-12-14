import Foundation
import LocalAuthentication
import Security

/// One provider API key in the keychain. The key is only ever handed to its provider's request;
/// it is never logged or shown again.
///
/// Budget keys live in the data protection keychain, stored by the app's own settings field: they
/// belong to the app and never raise a dialog. An entry a command-line tool put into the legacy
/// file keychain is not read: on 28.09.2026 reading one showed a SecurityAgent dialog and held the
/// start of every tile.
public struct ProviderBudgetKeychain: Sendable {
    let service: String
    let account: String
    let dataProtection: Bool
    private let operations: Operations

    public init(service: String, account: String = "api-key", dataProtection: Bool = true) {
        self.init(service: service, account: account, dataProtection: dataProtection, operations: Operations())
    }

    init(service: String, account: String = "api-key", dataProtection: Bool = true, operations: Operations) {
        self.service = service
        self.account = account
        self.dataProtection = dataProtection
        self.operations = operations
    }

    public static let elevenLabs = ProviderBudgetKeychain(service: "de.exampleorg.TerminalCockpit.budget.elevenlabs")
    /// The organization admin key, apart from the project keys; only the costs endpoint uses it.
    public static let openAIAdmin = ProviderBudgetKeychain(service: "de.exampleorg.TerminalCockpit.budget.openai-admin")
    public static let xAI = ProviderBudgetKeychain(service: "de.exampleorg.TerminalCockpit.budget.xai")
    /// Management keys authorize team billing, independently of the inference/model key.
    public static let xAIManagement =
        ProviderBudgetKeychain(service: "de.exampleorg.TerminalCockpit.budget.xai-management")

    /// Presence only: asks for attributes, never decrypts the secret or prompts.
    public var hasKey: Bool {
        (try? isConfigured()) == true
    }

    public func isConfigured() throws -> Bool {
        var query = noninteractiveQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = operations.copyAttributes(query as CFDictionary)
        if status == errSecItemNotFound {
            return false
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return true
    }

    public func save(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw KeychainError(status: errSecParam) }
        let data: [String: Any] = [kSecValueData as String: Data(trimmed.utf8)]
        let updated = operations.update(noninteractiveQuery as CFDictionary, data as CFDictionary)
        if updated == errSecSuccess {
            ProviderBudgetKeyReader.invalidate(id: service + "|" + account)
            return
        }
        guard updated == errSecItemNotFound else { throw KeychainError(status: updated) }
        var query = noninteractiveQuery
        query[kSecValueData as String] = Data(trimmed.utf8)
        let added = operations.add(query as CFDictionary)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
        ProviderBudgetKeyReader.invalidate(id: service + "|" + account)
    }

    public func remove() {
        try? removeExplicitly()
    }

    public func removeExplicitly() throws {
        let status = operations.delete(noninteractiveQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
        ProviderBudgetKeyReader.invalidate(id: service + "|" + account)
    }

    private var noninteractiveQuery: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = baseQuery
        query[kSecUseAuthenticationContext as String] = context
        return query
    }

    /// Blocking; only `ProviderBudgetKeyReader` calls it, off every actor and with a timeout.
    func key() -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = baseQuery
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty
        else { return nil }
        return key
    }

    private var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    struct Operations: Sendable {
        var copyAttributes: @Sendable (CFDictionary) -> OSStatus = { SecItemCopyMatching($0, nil) }
        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
        var add: @Sendable (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
        var delete: @Sendable (CFDictionary) -> OSStatus = { SecItemDelete($0) }
    }

    public struct KeychainError: Error, CustomNSError, Sendable {
        public let status: OSStatus
        public static var errorDomain: String {
            "ProviderBudgetKeychain"
        }

        public var errorCode: Int {
            Int(status)
        }
    }
}
