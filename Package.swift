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
    .target(name: "CoreDomain", exclude: ["CONTEXT.md"], swiftSettings: qualitySettings),
    // Area contract between core and surface (ADR 0062): no AppKit, no SwiftUI, no other module.
    .target(name: "CockpitProjection", exclude: ["CONTEXT.md"], swiftSettings: qualitySettings),
    .target(name: "AutomationDomain", dependencies: ["CoreDomain"], swiftSettings: qualitySettings),
    .target(
        name: "InboxFeature",
        dependencies: ["AutomationDomain", "CoreDomain", "DesignSystem"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "SchedulingFeature",
        dependencies: ["AutomationDomain", "CoreDomain", "DesignSystem", "InboxFeature"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "MailboxFeature",
        dependencies: ["AutomationDomain", "CoreDomain", "DesignSystem"],
        exclude: ["CONTEXT.md"],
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
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(name: "MacIntegration", dependencies: ["ProjectFeature"], swiftSettings: qualitySettings),
    .target(name: "Diagnostics", swiftSettings: qualitySettings),
    .target(
        name: "ProjectFeature",
        dependencies: ["CoreDomain", "PersistenceAPI"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "SessionInsightFeature",
        dependencies: ["CoreDomain", "PersistenceAPI", "ProjectFeature"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "CockpitInboxFeature",
        dependencies: ["CoreDomain", "PersistenceAPI", "ProjectFeature", "SessionInsightFeature"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "ReleaseChannelFeature",
        dependencies: ["CoreDomain", "PersistenceAPI", "ProjectFeature"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "BoardFeature",
        dependencies: ["CoreDomain"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    // Mac side of the Leitstand protocol (ADR 0064): Foundation only.
    .target(name: "LeitstandFeature", exclude: ["CONTEXT.md"], swiftSettings: qualitySettings),
    // WebSocket client to the Leitstand relay (ADR 0064): Foundation and LeitstandFeature only.
    .target(
        name: "LeitstandRelayAdapter",
        dependencies: ["LeitstandFeature"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "GitHubBoardAdapter",
        dependencies: ["CoreDomain"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "SessionFeature",
        dependencies: [
            "CoreDomain", "CodexAPI", "InstructionFeature", "MemoryFeature", "PersistenceAPI",
            "TerminalAPI",
        ],
        exclude: ["CONTEXT.md"],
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
        // DesignSystem is AppKit; the iPhone app builds this module too (TC#131).
        dependencies: [.target(name: "DesignSystem", condition: .when(platforms: [.macOS])), "VoiceConversationAPI"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "OrchestrationFeature",
        dependencies: ["CodexAPI", "CoreDomain", "PersistenceAPI", "VoiceConversationAPI"],
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
    .target(
        name: "AppShell",
        dependencies: [
            "AccountFeature", "AccountRuntimeAdapter", "BoardFeature", "GitHubBoardAdapter", "CodexAPI", "CoreDomain",
            "CockpitProjection", "DesignSystem", "Diagnostics",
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
        exclude: ["CONTEXT.md"],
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
        exclude: ["CONTEXT.md"],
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
        exclude: ["CONTEXT.md"],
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
        exclude: ["CONTEXT.md"],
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
        exclude: ["CONTEXT.md"], swiftSettings: qualitySettings,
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
            "CodexAPI", "CodexAppServerAdapter", "CodexLaunchAdapter", "CodexRuntime", "CoreDomain", "SessionFeature",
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
        exclude: ["CONTEXT.md"],
        swiftSettings: qualitySettings,
    ),
]

let testTargets: [Target] = [
    .testTarget(
        name: "InboxFeatureTests",
        dependencies: ["InboxFeature", "AutomationDomain", "CoreDomain", "DesignSystem"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "AppleMailAdapterTests",
        dependencies: ["AppleMailAdapter", "AutomationDomain", "MailboxFeature"],
        resources: [.copy("Fixtures")],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "ClaudeCLIAdapterTests",
        dependencies: ["ClaudeCLIAdapter", "TerminalAPI"],
        resources: [.copy("Fixtures")],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "OpenCodeAdapterTests",
        dependencies: ["OpenCodeAdapter", "CoreDomain", "TerminalAPI"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "AntigravityAdapterTests",
        dependencies: ["AntigravityAdapter", "CoreDomain", "TerminalAPI", "TestSupport"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "TerminalCockpitSpikeTests",
        dependencies: ["CodexRuntime", "TerminalAPI", "TerminalCockpitSpike"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "CockpitBenchmarkTests",
        dependencies: [
            "CockpitBenchmark", "CodexRuntime", "PerformanceSupport", "TerminalAPI", "TerminalSwiftTermAdapter",
        ],
        swiftSettings: qualitySettings,
    ),
    .testTarget(name: "CoreDomainTests", dependencies: ["CoreDomain"], swiftSettings: qualitySettings),
    .testTarget(
        name: "BoardFeatureTests",
        dependencies: ["BoardFeature", "CoreDomain"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "CockpitInboxFeatureTests",
        dependencies: ["CockpitInboxFeature", "CoreDomain"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "GitHubBoardAdapterTests",
        dependencies: ["GitHubBoardAdapter", "CoreDomain"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "CodexAppServerProtocolTests",
        dependencies: ["CodexAppServerProtocol"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "CodexAppServerClientTests",
        dependencies: ["CodexAppServerClient", "CodexAppServerProtocol", "CodexRuntime"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "CodexAppServerProbeTests",
        dependencies: ["CodexAppServerClient", "CodexAppServerProbe", "CodexAppServerProtocol", "CodexRuntime"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "CodexProfileLoginProbeTests",
        dependencies: ["CodexAppServerProtocol", "CodexProfileLoginProbe", "CodexRuntime"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "CodexAppServerAdapterTests",
        dependencies: [
            "CodexAPI",
            "CodexAppServerAdapter",
            "CodexAppServerClient",
            "CodexAppServerProtocol",
            "CodexRuntime",
            "CoreDomain",
        ],
        swiftSettings: qualitySettings,
    ),
    .testTarget(name: "CodexRuntimeTests", dependencies: ["CodexRuntime"], swiftSettings: qualitySettings),
    .testTarget(
        name: "CodexLaunchAdapterTests",
        dependencies: ["CodexLaunchAdapter", "CodexRuntime", "SessionFeature", "TerminalAPI"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(name: "TerminalAPITests", dependencies: ["TerminalAPI"], swiftSettings: qualitySettings),
    .testTarget(
        name: "TerminalHostProtocolTests",
        dependencies: ["TerminalHostProtocol"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "RemoteSessionHostAdapterTests",
        dependencies: ["RemoteSessionHostAdapter", "TerminalAPI", "TerminalHostProtocol"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "TerminalHostRuntimeAdapterTests",
        dependencies: ["TerminalHostRuntimeAdapter", "TerminalHostProtocol"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "TerminalCockpitPTYHostTests",
        dependencies: ["TerminalCockpitPTYHost", "TerminalHostProtocol", "PerformanceSupport"],
        exclude: ["host_admission_e2e.py"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "TerminalSwiftTermAdapterTests",
        dependencies: ["TerminalAPI", "TerminalHostProtocol", "TerminalSwiftTermAdapter", "TestSupport"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(name: "DesignSystemTests", dependencies: ["DesignSystem"], swiftSettings: qualitySettings),
    .testTarget(
        name: "SessionFeatureTests",
        dependencies: [
            "CodexAPI", "CoreDomain", "InstructionFeature", "MemoryFeature", "PersistenceAPI", "SessionFeature",
            "TerminalAPI", "TestSupport",
            "TerminalSwiftTermAdapter",
        ],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "AppShellTests",
        dependencies: [
            "AccountFeature", "AppShell", "AutomationDomain", "BoardFeature", "ClaudeCLIAdapter",
            "CloudKitCompanionAdapter", "CockpitInboxFeature", "CockpitProjection", "CodexAPI",
            "CodexAppServerClient", "CodexAppServerProtocol",
            "CodexRuntime",
            "CompanionAPI", "CompanionFeature", "CompanionSecurity", "CoreDomain", "DesignSystem", "Diagnostics",
            "GitHubBoardAdapter", "GitWorkspaceAdapter",
            "InstructionFeature", "LeitstandFeature",
            "MailboxFeature", "MemoryFeature", "ModelFeature", "OpenCodeAdapter", "AntigravityAdapter",
            "OrchestrationFeature",
            "OrchestrationRuntimeAdapter", "MacIntegration",
            "PerformanceSupport", "PersistenceAPI", "ProjectFeature", "ReleaseChannelFeature",
            "SQLitePersistenceAdapter",
            "SchedulingFeature",
            "SessionFeature", "SessionInsightFeature", "TerminalAPI", "TerminalHostProtocol",
            "TerminalHostRuntimeAdapter",
            "TerminalSwiftTermAdapter", "UsageFeature", "VoiceConversationAPI", "VoiceInputFeature", "TestSupport",
        ],
        swiftSettings: qualitySettings,
    ),
    .testTarget(name: "DiagnosticsTests", dependencies: ["Diagnostics"], swiftSettings: qualitySettings),
    .testTarget(name: "PerformanceSupportTests", dependencies: ["PerformanceSupport"], swiftSettings: qualitySettings),
    .testTarget(
        name: "MacIntegrationTests",
        dependencies: ["MacIntegration", "ProjectFeature", "TestSupport"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "ProjectFeatureTests",
        dependencies: [
            "CoreDomain", "GitWorkspaceAdapter", "PersistenceAPI", "ProjectFeature", "SQLitePersistenceAdapter",
            "CockpitInboxFeature", "SessionInsightFeature", "ReleaseChannelFeature",
        ],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "ReleaseChannelFeatureTests",
        dependencies: ["GitWorkspaceAdapter", "ReleaseChannelFeature"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "SQLitePersistenceAdapterTests",
        dependencies: [
            "AutomationDomain", "CoreDomain", "InboxFeature", "PersistenceAPI", "SQLitePersistenceAdapter",
        ],
        swiftSettings: qualitySettings,
        linkerSettings: [.linkedLibrary("sqlite3")],
    ),
    .testTarget(
        name: "AccountFeatureTests",
        dependencies: ["AccountFeature", "SQLitePersistenceAdapter"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "AccountRuntimeAdapterTests",
        dependencies: [
            "AccountFeature", "AccountRuntimeAdapter", "CodexAPI", "CodexRuntime", "CoreDomain", "ModelFeature",
            "MemoryFeature", "OrchestrationFeature", "PersistenceAPI", "SessionFeature", "UsageFeature", "TestSupport",
        ],
        swiftSettings: qualitySettings,
        linkerSettings: [.linkedLibrary("sqlite3")],
    ),
    .testTarget(
        name: "UsageFeatureTests",
        dependencies: ["CodexAPI", "CoreDomain", "UsageFeature"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "ModelFeatureTests",
        dependencies: ["CodexAPI", "CoreDomain", "ModelFeature"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "TerminalCockpitMemoryServerTests",
        dependencies: [
            "CockpitInboxFeature", "CoreDomain", "GitWorkspaceAdapter", "PersistenceAPI", "ProjectFeature",
            "ReleaseChannelFeature", "SQLitePersistenceAdapter", "SessionInsightFeature", "TerminalCockpitMemoryServer",
        ],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "MemoryFeatureTests",
        dependencies: ["CoreDomain", "MemoryFeature"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "InstructionFeatureTests",
        dependencies: ["InstructionFeature"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "VoiceInputFeatureTests",
        dependencies: ["CoreDomain", "VoiceInputFeature"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "OrchestrationFeatureTests",
        dependencies: [
            "CodexAPI", "CodexAppServerClient", "CodexAppServerProtocol", "CodexRuntime", "CoreDomain",
            "OrchestrationFeature",
            "OrchestrationRuntimeAdapter", "PersistenceAPI", "VoiceConversationAPI",
        ],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "OrchestrationRuntimeAdapterTests",
        dependencies: ["CodexAppServerProtocol", "CoreDomain", "OrchestrationFeature", "OrchestrationRuntimeAdapter"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "VoiceConversationFeatureTests",
        dependencies: ["VoiceConversationAPI", "VoiceConversationFeature", "TestSupport"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "VoiceConversationAdapterTests",
        dependencies: ["VoiceConversationAPI", "VoiceConversationFeature", "VoiceConversationAdapter", "TestSupport"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "CloudKitCompanionAdapterTests",
        dependencies: ["CloudKitCompanionAdapter", "CompanionAPI", "CompanionSecurity", "VoiceConversationAPI"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(name: "CompanionSecurityTests", dependencies: ["CompanionSecurity"], swiftSettings: qualitySettings),
    .testTarget(name: "CompanionAPITests", dependencies: ["CompanionAPI"], swiftSettings: qualitySettings),
    .testTarget(
        name: "CompanionFeatureTests",
        dependencies: ["CompanionAPI", "CompanionFeature", "VoiceConversationAPI", "TestSupport"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "JevDecisionAdapterTests",
        dependencies: ["CoreDomain", "JevDecisionAdapter", "TestSupport"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(
        name: "VoiceInputSpeechAdapterTests",
        dependencies: ["VoiceInputFeature", "VoiceInputSpeechAdapter"],
        swiftSettings: qualitySettings,
    ),
    .testTarget(name: "TestSupportTests", dependencies: ["TestSupport"], swiftSettings: qualitySettings),
    .testTarget(name: "CockpitProjectionTests", dependencies: ["CockpitProjection"], swiftSettings: qualitySettings),
    .testTarget(name: "LeitstandFeatureTests", dependencies: ["LeitstandFeature"], swiftSettings: qualitySettings),
    .testTarget(
        name: "LeitstandRelayAdapterTests",
        dependencies: ["LeitstandRelayAdapter", "LeitstandFeature"],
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
    targets: architectureTargets + adapterTargets + supportTargets + executableTargets + testTargets,
    swiftLanguageModes: [.v6],
)
