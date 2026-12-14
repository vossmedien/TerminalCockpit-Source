import Foundation

public enum CapabilitySource: String, Codable, Equatable, Sendable {
    case generatedSchema
    case conservativeFallback
}

public enum MethodAvailability: String, Codable, Equatable, Sendable {
    case stable
    case experimental
    case unsupported
}

public enum AppServerRequestMethod: String, CaseIterable, Codable, Equatable, Sendable {
    case initialize
    case threadStart = "thread/start"
    case threadList = "thread/list"
    case threadRead = "thread/read"
    case threadResume = "thread/resume"
    case threadInjectItems = "thread/inject_items"
    case threadNameSet = "thread/name/set"
    case turnStart = "turn/start"
    case turnInterrupt = "turn/interrupt"
    case modelList = "model/list"
    case accountRead = "account/read"
    case accountRateLimitsRead = "account/rateLimits/read"
    case accountUsageRead = "account/usage/read"
    case accountLoginStart = "account/login/start"
}

public struct CodexCapabilityReport: Codable, Equatable, Sendable {
    public let cliVersion: String
    public let source: CapabilitySource
    public let stableMethods: Set<String>
    public let experimentalMethods: Set<String>
    public let diagnostic: String?
    public let serverRequests: CodexServerRequestCapabilityReport?

    public init(
        cliVersion: String,
        source: CapabilitySource,
        stableMethods: Set<String>,
        experimentalMethods: Set<String>,
        diagnostic: String?,
        serverRequests: CodexServerRequestCapabilityReport? = nil,
    ) {
        self.cliVersion = cliVersion
        self.source = source
        self.stableMethods = stableMethods
        self.experimentalMethods = experimentalMethods
        self.diagnostic = diagnostic
        self.serverRequests = serverRequests
    }

    public func availability(of method: String) -> MethodAvailability {
        if stableMethods.contains(method) {
            return .stable
        }
        if experimentalMethods.contains(method) {
            return .experimental
        }
        return .unsupported
    }

    public func availability(of method: AppServerRequestMethod) -> MethodAvailability {
        availability(of: method.rawValue)
    }
}

public struct RequiredAppServerCapability: Equatable, Sendable {
    public let requestMethod: AppServerRequestMethod
    public let fallback: String

    public var method: String {
        requestMethod.rawValue
    }

    public init(requestMethod: AppServerRequestMethod, fallback: String) {
        self.requestMethod = requestMethod
        self.fallback = fallback
    }
}

public extension RequiredAppServerCapability {
    static let cockpitRequirements = [
        Self(
            requestMethod: .threadStart,
            fallback: String(localized: "Neue CLI-Session ohne Metadatenintegration starten.", bundle: .main),
        ),
        Self(
            requestMethod: .threadList,
            fallback: String(localized: "Projektordner öffnen und `codex resume` anbieten.", bundle: .main),
        ),
        Self(
            requestMethod: .threadRead,
            fallback: String(localized: "Nur lokal bekannte Sessionmetadaten anzeigen.", bundle: .main),
        ),
        Self(
            requestMethod: .threadResume,
            fallback: String(localized: "Codex-TUI mit manueller Resume-Auswahl öffnen.", bundle: .main),
        ),
        Self(
            requestMethod: .threadInjectItems,
            fallback: String(localized: "Übergabe als editierbaren Startprompt einfügen.", bundle: .main),
        ),
        Self(
            requestMethod: .modelList,
            fallback: String(localized: "Freie Modell-ID plus installierte CLI-Vorgabe verwenden.", bundle: .main),
        ),
        Self(
            requestMethod: .accountRead,
            fallback: String(localized: "Accountstatus als unbekannt markieren und Login anbieten.", bundle: .main),
        ),
        Self(
            requestMethod: .accountRateLimitsRead,
            fallback: String(localized: "Nutzung als nicht verfügbar mit Quelle anzeigen.", bundle: .main),
        ),
        Self(
            requestMethod: .accountUsageRead,
            fallback: String(
                localized: "Tokenaktivität ausblenden; Rate-Limit-Fenster bleiben separat verfügbar.",
                bundle: .main,
            ),
        ),
    ]

    static let probeSupportRequirements = [
        Self(
            requestMethod: .threadNameSet,
            fallback: String(
                localized: "Den lokalen Anzeigenamen beibehalten und Codex nicht umbenennen.",
                bundle: .main,
            ),
        ),
    ]

    static let profileLoginRequirements = [
        Self(
            requestMethod: .accountRead,
            fallback: String(
                localized: "Den Accountstatus nicht vorab prüfen und den Login sicher abbrechen.",
                bundle: .main,
            ),
        ),
        Self(
            requestMethod: .accountLoginStart,
            fallback: String(localized: "Den offiziellen Codex-Login als Nutzer-Hand-off anbieten.", bundle: .main),
        ),
    ]

    static let appServerProbeRequirements = cockpitRequirements + probeSupportRequirements
}
