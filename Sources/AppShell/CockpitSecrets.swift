import CompanionFeature
import Foundation
import MacIntegration

extension CockpitSecretStore {
    static let cockpit: CockpitSecretStore = {
        let isApp = Bundle.main.bundleIdentifier?.hasPrefix("de.exampleorg.TerminalCockpit") == true
        let store = isApp
            ? CockpitSecretStore(keychain: .dataProtection(), legacy: .cockpit)
            : CockpitSecretStore(keychain: .memory(), legacy: nil)
        store.prefetch()
        return store
    }()

    func string(_ item: Item) -> String? {
        guard case let .value(data) = current(item) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension CompanionChangeTokenStore {
    static func keychain(_ secrets: CockpitSecretStore = .cockpit) -> Self {
        Self(
            load: {
                switch await secrets.value(.companionPhoneToken) {
                case let .value(data): .token(data)
                case .absent: .token(nil)
                case .unavailable: .unavailable
                }
            },
            save: { secrets.set(.companionPhoneToken, $0) },
        )
    }
}
