// swift-tools-version: 6.2

import PackageDescription

let qualitySettings: [SwiftSetting] = [
    .unsafeFlags(["-warnings-as-errors", "-strict-concurrency=complete"]),
]

let architectureProducts = [
    "AppShell", "DesignSystem", "CoreDomain", "ProjectFeature", "SessionFeature",
    "AccountFeature", "UsageFeature", "ModelFeature", "MemoryFeature", "InstructionFeature",
    "SettingsFeature", "VoiceInputFeature", "VoiceConversationAPI", "VoiceConversationFeature", "TerminalAPI",
    "CodexAPI",
    "PersistenceAPI", "CodexLaunchAdapter", "MacIntegration", "Diagnostics",
    "OrchestrationFeature", "OrchestrationRuntimeAdapter", "ClaudeCLIAdapter", "CompanionAPI", "CompanionFeature",
    "CompanionSecurity",
    "AutomationDomain", "InboxFeature", "SchedulingFeature", "MailboxFeature", "AppleMailAdapter",
    "GitWorkspaceAdapter", "OpenCodeAdapter", "AntigravityAdapter",
    "CockpitInboxFeature", "SessionInsightFeature", "ReleaseChannelFeature", "CockpitProjection",
].map { Product.library(name: $0, targets: [$0]) }

let architectureTargets: [Target] = [
    .target(name: "CoreDomain", swiftSettings: qualitySettings),
    // Area contract between core and surface (ADR 0062): no AppKit, no SwiftUI, no other module.
    .target(name: "CockpitProjection", swiftSettings: qualitySettings),
    .target(name: "AutomationDomain", dependencies: ["CoreDomain"], swiftSettings: qualitySettings),
    .target(
        name: "InboxFeature",
        dependencies: ["AutomationDomain", "CoreDomain", "DesignSystem"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "SchedulingFeature",
        dependencies: ["AutomationDomain", "CoreDomain", "DesignSystem", "InboxFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "MailboxFeature",
        dependencies: ["AutomationDomain", "CoreDomain", "DesignSystem"],
        swiftSettings: qualitySettings,
    ),
    .target(name: "CompanionSecurity", swiftSettings: qualitySettings),
    .target(name: "CompanionAPI", dependencies: ["VoiceConversationAPI"], swiftSettings: qualitySettings),
    .target(
        name: "CompanionFeature",
        dependencies: ["CompanionAPI", "VoiceConversationAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(name: "DesignSystem", swiftSettings: qualitySettings),
    .target(name: "TerminalAPI", swiftSettings: qualitySettings),
    .target(name: "TerminalHostProtocol", swiftSettings: qualitySettings),
    .target(name: "CodexAPI", dependencies: ["CoreDomain"], swiftSettings: qualitySettings),
    .target(
        name: "PersistenceAPI",
        dependencies: ["CoreDomain"],
        swiftSettings: qualitySettings,
    ),
    .target(name: "MacIntegration", dependencies: ["ProjectFeature"], swiftSettings: qualitySettings),
    .target(name: "Diagnostics", swiftSettings: qualitySettings),
    .target(
        name: "ProjectFeature",
        dependencies: ["CoreDomain", "PersistenceAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "SessionInsightFeature",
        dependencies: ["CoreDomain", "PersistenceAPI", "ProjectFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "CockpitInboxFeature",
        dependencies: ["CoreDomain", "PersistenceAPI", "ProjectFeature", "SessionInsightFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "ReleaseChannelFeature",
        dependencies: ["CoreDomain", "PersistenceAPI", "ProjectFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "BoardFeature",
        dependencies: ["CoreDomain"],
        swiftSettings: qualitySettings,
    ),
    // Mac side of the Leitstand protocol (ADR 0064): Foundation only.
    .target(name: "LeitstandFeature", swiftSettings: qualitySettings),
    // WebSocket client to the Leitstand relay (ADR 0064): Foundation and LeitstandFeature only.
    .target(
        name: "LeitstandRelayAdapter",
        dependencies: ["LeitstandFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "GitHubBoardAdapter",
        dependencies: ["CoreDomain"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "SessionFeature",
        dependencies: [
            "CoreDomain", "CodexAPI", "InstructionFeature", "MemoryFeature", "PersistenceAPI",
            "TerminalAPI",
        ],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "AccountFeature",
        dependencies: ["CodexAPI", "CoreDomain", "PersistenceAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(name: "UsageFeature", dependencies: ["CodexAPI", "CoreDomain"], swiftSettings: qualitySettings),
    .target(name: "ModelFeature", dependencies: ["CodexAPI", "CoreDomain"], swiftSettings: qualitySettings),
    .target(name: "MemoryFeature", dependencies: ["CoreDomain"], swiftSettings: qualitySettings),
    .target(name: "InstructionFeature", swiftSettings: qualitySettings),
    .target(
        name: "SettingsFeature",
        swiftSettings: qualitySettings,
    ),
    .target(name: "VoiceInputFeature", swiftSettings: qualitySettings),
    .target(name: "VoiceConversationAPI", swiftSettings: qualitySettings),
    .target(
        name: "VoiceConversationFeature",
        dependencies: [.target(name: "DesignSystem", condition: .when(platforms: [.macOS])), "VoiceConversationAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "OrchestrationFeature",
        dependencies: ["CodexAPI", "CoreDomain", "PersistenceAPI", "VoiceConversationAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "AppShell",
        dependencies: [
            "AccountFeature", "AccountRuntimeAdapter", "BoardFeature", "GitHubBoardAdapter", "CodexAPI", "CoreDomain",
            "CockpitProjection", "DesignSystem",
            "Diagnostics",
            "AutomationDomain", "InboxFeature", "SchedulingFeature", "MailboxFeature", "AppleMailAdapter",
            "InstructionFeature", "MacIntegration", "GitWorkspaceAdapter",
            "PersistenceAPI", "PerformanceSupport", "MemoryFeature", "ModelFeature", "ProjectFeature",
            "CockpitInboxFeature", "SessionInsightFeature", "ReleaseChannelFeature",
            "SessionFeature", "TerminalAPI", "TerminalSwiftTermAdapter", "UsageFeature", "VoiceInputFeature",
            "OrchestrationFeature", "TerminalHostProtocol", "TerminalHostRuntimeAdapter",
            "VoiceConversationAPI", "VoiceConversationFeature", "VoiceConversationAdapter",
            "ClaudeCLIAdapter", "CodexRuntime", "CompanionAPI", "CompanionFeature", "CloudKitCompanionAdapter",
            "CompanionSecurity", "OpenCodeAdapter", "AntigravityAdapter", "RemoteSessionHostAdapter",
            "LeitstandFeature", "LeitstandRelayAdapter",
        ],
        swiftSettings: qualitySettings,
    ),
]

let adapterTargets: [Target] = [
    .target(
        name: "TerminalHostRuntimeAdapter",
        dependencies: ["TerminalHostProtocol"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "RemoteSessionHostAdapter",
        dependencies: ["TerminalAPI", "TerminalHostProtocol"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "AppleMailAdapter",
        dependencies: ["AutomationDomain", "MailboxFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "GitWorkspaceAdapter",
        dependencies: ["ProjectFeature", "CockpitInboxFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "VoiceConversationAdapter",
        dependencies: ["VoiceConversationAPI", "VoiceConversationFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(name: "JevDecisionAdapter", dependencies: ["CoreDomain"], swiftSettings: qualitySettings),
    .target(
        name: "CloudKitCompanionAdapter",
        dependencies: ["CompanionAPI", "CompanionSecurity", "VoiceConversationAPI", "VoiceConversationFeature"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "ClaudeCLIAdapter",
        dependencies: ["CoreDomain", "Diagnostics", "TerminalAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "OpenCodeAdapter",
        dependencies: ["CoreDomain", "TerminalAPI"],
        resources: [.copy("Resources/opencode-model-policies.json")],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "AntigravityAdapter",
        dependencies: ["CoreDomain", "TerminalAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "OrchestrationRuntimeAdapter",
        dependencies: [
            "CodexAPI", "CodexAppServerClient", "CodexAppServerProtocol", "CodexRuntime", "CoreDomain",
            "OrchestrationFeature", "OpenCodeAdapter",
        ],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "PerformanceSupport",
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "CodexAppServerProtocol",
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "CodexRuntime",
        resources: [.copy("Resources/deepseek-models.json")],
        swiftSettings: qualitySettings,
        linkerSettings: [.linkedFramework("Security")],
    ),
    .target(
        name: "CodexLaunchAdapter",
        dependencies: ["CodexRuntime", "SessionFeature", "TerminalAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "CodexAppServerClient",
        dependencies: ["CodexAppServerProtocol", "CodexRuntime"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "CodexAppServerAdapter",
        dependencies: [
            "CodexAPI", "CodexAppServerClient", "CodexAppServerProtocol", "CodexRuntime", "CoreDomain",
        ],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "TerminalSwiftTermAdapter",
        dependencies: [
            "TerminalAPI",
            "TerminalHostProtocol",
            .product(name: "SwiftTerm", package: "SwiftTerm"),
        ],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "SQLitePersistenceAdapter",
        dependencies: ["CoreDomain", "PersistenceAPI", "AutomationDomain", "InboxFeature", "SchedulingFeature"],
        swiftSettings: qualitySettings,
        linkerSettings: [.linkedLibrary("sqlite3")],
    ),
    .target(
        name: "AccountRuntimeAdapter",
        dependencies: [
            "AccountFeature", "AntigravityAdapter", "CodexAPI", "CodexAppServerAdapter", "CodexRuntime", "CoreDomain",
            "PersistenceAPI", "ModelFeature", "SessionFeature", "UsageFeature", "OrchestrationFeature",
        ],
        swiftSettings: qualitySettings,
        linkerSettings: [.linkedLibrary("sqlite3")],
    ),
    .target(
        name: "VoiceInputSpeechAdapter",
        dependencies: [
            "VoiceInputFeature",
            .product(name: "WhisperKit", package: "argmax-oss-swift"),
        ],
        swiftSettings: qualitySettings,
    ),
]

/// Volatile preference suites for tests and labs; it never ships in a product of its own.
let supportTargets: [Target] = [
    .target(name: "TestSupport", swiftSettings: qualitySettings),
]

let executableTargets: [Target] = [
    .executableTarget(
        name: "TerminalCockpitSpike",
        dependencies: ["CodexRuntime", "TerminalAPI", "TerminalSwiftTermAdapter"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "TerminalSoak",
        dependencies: ["PerformanceSupport", "TerminalAPI", "TerminalSwiftTermAdapter"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "CodexAppServerProbe",
        dependencies: ["CodexAppServerClient", "CodexAppServerProtocol", "CodexRuntime"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "CodexProfileLoginProbe",
        dependencies: ["CodexAppServerClient", "CodexAppServerProtocol", "CodexRuntime"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "CockpitBenchmark",
        dependencies: ["CodexRuntime", "PerformanceSupport", "TerminalAPI", "TerminalSwiftTermAdapter"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "CodexRuntimeProbe",
        dependencies: ["CodexLaunchAdapter", "CodexRuntime", "SessionFeature"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M23VirtualizationProbe",
        dependencies: ["TerminalAPI", "TerminalSwiftTermAdapter"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M31SessionCatalogProbe",
        dependencies: [
            "CodexAPI", "CodexAppServerAdapter", "CodexRuntime", "CoreDomain", "SessionFeature",
        ],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M32SessionCommandsProbe",
        dependencies: ["CodexAppServerClient", "CodexAppServerProtocol", "CodexRuntime"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M41AccountIsolationProbe",
        dependencies: [
            "AccountRuntimeAdapter", "CodexAPI", "CodexAppServerAdapter", "CodexRuntime", "CoreDomain",
        ],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M43HandoffProbe",
        dependencies: [
            "CodexAPI", "CodexAppServerAdapter", "CodexLaunchAdapter", "CodexRuntime", "CoreDomain",
            "SessionFeature",
        ],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M43NativeFixture",
        dependencies: [
            "CodexAPI", "CodexAppServerAdapter", "CodexRuntime", "CoreDomain", "PersistenceAPI",
            "SQLitePersistenceAdapter",
        ],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M51ModelProbe",
        dependencies: ["CodexAPI", "CodexAppServerAdapter", "CodexRuntime", "CoreDomain"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M51NativeFixture",
        dependencies: [
            "CodexAPI", "CodexAppServerAdapter", "CodexRuntime", "CoreDomain", "PersistenceAPI",
            "SQLitePersistenceAdapter",
        ],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M52NativeFixture",
        dependencies: ["CoreDomain", "PersistenceAPI", "SQLitePersistenceAdapter"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M53NativeFixture",
        dependencies: ["CoreDomain", "PersistenceAPI", "SQLitePersistenceAdapter"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M54InstructionProbe",
        dependencies: ["CodexAppServerClient", "CodexAppServerProtocol", "CodexRuntime", "InstructionFeature"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M62NativeFixture",
        dependencies: ["CoreDomain", "PersistenceAPI", "SQLitePersistenceAdapter"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M81NativeFixture",
        dependencies: ["CoreDomain", "PersistenceAPI", "SQLitePersistenceAdapter"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "M62NativeFixtureApp",
        dependencies: [
            "AccountFeature",
            "AppShell",
            "CodexAPI",
            "CodexAppServerClient",
            "CodexAppServerProtocol",
            "CodexRuntime",
            "CoreDomain",
            "DesignSystem",
            "Diagnostics",
            "SessionFeature",
            "SQLitePersistenceAdapter",
            "TerminalAPI",
            "VoiceInputFeature",
            "VoiceInputSpeechAdapter",
        ],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "TerminalCockpitPTYHost",
        dependencies: ["TerminalHostProtocol", "PerformanceSupport"],
        swiftSettings: qualitySettings,
    ),
    .executableTarget(
        name: "TerminalCockpitMemoryServer",
        dependencies: [
            "CoreDomain", "GitWorkspaceAdapter", "MemoryFeature", "PersistenceAPI", "ProjectFeature",
            "SQLitePersistenceAdapter", "CockpitInboxFeature", "SessionInsightFeature", "ReleaseChannelFeature",
        ],
        swiftSettings: qualitySettings,
    ),
]

let package = Package(
    name: "TerminalCockpit",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: architectureProducts + [
        .library(name: "CodexAppServerProtocol", targets: ["CodexAppServerProtocol"]),
        .library(name: "CodexAppServerClient", targets: ["CodexAppServerClient"]),
        .library(name: "CodexRuntime", targets: ["CodexRuntime"]),
        .library(name: "CodexAppServerAdapter", targets: ["CodexAppServerAdapter"]),
        .library(name: "TerminalSwiftTermAdapter", targets: ["TerminalSwiftTermAdapter"]),
        .library(name: "SQLitePersistenceAdapter", targets: ["SQLitePersistenceAdapter"]),
        .library(name: "AccountRuntimeAdapter", targets: ["AccountRuntimeAdapter"]),
        .library(name: "VoiceInputSpeechAdapter", targets: ["VoiceInputSpeechAdapter"]),
        .library(name: "VoiceConversationAdapter", targets: ["VoiceConversationAdapter"]),
        .library(name: "JevDecisionAdapter", targets: ["JevDecisionAdapter"]),
        .library(name: "PerformanceSupport", targets: ["PerformanceSupport"]),
        .library(name: "TestSupport", targets: ["TestSupport"]),
        .library(name: "CloudKitCompanionAdapter", targets: ["CloudKitCompanionAdapter"]),
        .library(name: "LeitstandFeature", targets: ["LeitstandFeature"]),
        .library(name: "LeitstandRelayAdapter", targets: ["LeitstandRelayAdapter"]),
        .executable(name: "TerminalCockpitSpike", targets: ["TerminalCockpitSpike"]),
        .executable(name: "TerminalSoak", targets: ["TerminalSoak"]),
        .executable(name: "CodexAppServerProbe", targets: ["CodexAppServerProbe"]),
        .executable(name: "CodexProfileLoginProbe", targets: ["CodexProfileLoginProbe"]),
        .executable(name: "CockpitBenchmark", targets: ["CockpitBenchmark"]),
        .executable(name: "CodexRuntimeProbe", targets: ["CodexRuntimeProbe"]),
        .executable(name: "M23VirtualizationProbe", targets: ["M23VirtualizationProbe"]),
        .executable(name: "M31SessionCatalogProbe", targets: ["M31SessionCatalogProbe"]),
        .executable(name: "M32SessionCommandsProbe", targets: ["M32SessionCommandsProbe"]),
        .executable(name: "M41AccountIsolationProbe", targets: ["M41AccountIsolationProbe"]),
        .executable(name: "M43HandoffProbe", targets: ["M43HandoffProbe"]),
        .executable(name: "M43NativeFixture", targets: ["M43NativeFixture"]),
        .executable(name: "M51ModelProbe", targets: ["M51ModelProbe"]),
        .executable(name: "M51NativeFixture", targets: ["M51NativeFixture"]),
        .executable(name: "M52NativeFixture", targets: ["M52NativeFixture"]),
        .executable(name: "M53NativeFixture", targets: ["M53NativeFixture"]),
        .executable(name: "M54InstructionProbe", targets: ["M54InstructionProbe"]),
        .executable(name: "M81NativeFixture", targets: ["M81NativeFixture"]),
        .executable(name: "TerminalCockpitMemoryServer", targets: ["TerminalCockpitMemoryServer"]),
        .executable(name: "TerminalCockpitPTYHost", targets: ["TerminalCockpitPTYHost"]),
        .library(name: "TerminalHostProtocol", targets: ["TerminalHostProtocol"]),
        .library(name: "TerminalHostRuntimeAdapter", targets: ["TerminalHostRuntimeAdapter"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.0"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.19.0"),
    ],
    // The public source archive intentionally omits internal test suites and fixtures.
    targets: architectureTargets + adapterTargets + supportTargets + executableTargets,
    swiftLanguageModes: [.v6],
)
