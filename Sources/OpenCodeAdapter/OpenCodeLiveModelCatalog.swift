import Foundation

/// One model the installed OpenCode CLI reports as available. The CLI prints `provider/model`,
/// e.g. `opencode/deepseek-v4.1-flash-free` (Zen) or `opencode-go/deepseek-v4-pro` (Go plan).
public struct OpenCodeLiveModel: Equatable, Sendable, Identifiable {
    /// The exact string the CLI accepts for `--model`.
    public let qualifiedID: String
    /// `opencode` or `opencode-go`.
    public let providerPrefix: String
    /// The model part without its provider prefix.
    public let modelID: String
    public let displayName: String
    /// The CLI's own name ends in `-free`; the free-worker policy still decides where it may run.
    public var isFree: Bool

    public var id: String {
        qualifiedID
    }

    public init(qualifiedID: String, providerPrefix: String, modelID: String, displayName: String, isFree: Bool) {
        self.qualifiedID = qualifiedID
        self.providerPrefix = providerPrefix
        self.modelID = modelID
        self.displayName = displayName
        self.isFree = isFree
    }
}

/// The live `opencode models` list, kept for a short while. The free-worker policy
/// (`OpenCodeFreeModels`) stays the separate source for automatic routing; this catalog only
/// answers "what can this installation run", so a paid Go model is selectable like any other
/// provider's model.
public actor OpenCodeLiveModelCatalog {
    /// Runs the CLI and returns its raw output, or nil when it cannot be read.
    public typealias Listing = @Sendable () async -> String?

    /// The provider prefixes the Cockpit's OpenCode launch accepts.
    public static let supportedPrefixes = ["opencode", "opencode-go"]

    private let listing: Listing
    private let maxAge: TimeInterval
    private let now: @Sendable () -> Date
    private var cached: (models: [OpenCodeLiveModel], at: Date)?
    private var flight: Task<[OpenCodeLiveModel], Never>?

    /// The listing is required: every caller names an account home and therefore the shared
    /// allowlist. There is no fallback to the user's `~` or the full process environment.
    public init(
        maxAge: TimeInterval = 600, now: @escaping @Sendable () -> Date = { Date() },
        listing: @escaping Listing,
    ) {
        self.maxAge = maxAge
        self.now = now
        self.listing = listing
    }

    /// The cached list while it is younger than `maxAge`; an unreadable or empty run keeps the
    /// last good list instead of making every model disappear.
    public func models(forceRefresh: Bool = false) async -> [OpenCodeLiveModel] {
        if !forceRefresh, let cached, now().timeIntervalSince(cached.at) < maxAge {
            return cached.models
        }
        if let flight {
            return await flight.value
        }
        let listing = listing
        let task = Task { await Self.parse(listing() ?? "") }
        flight = task
        let models = await task.value
        flight = nil
        guard !models.isEmpty else { return cached?.models ?? [] }
        cached = (models, now())
        return models
    }

    /// Parses `opencode models` output. Blank lines, comments and anything outside the supported
    /// provider prefixes are ignored; duplicates collapse to the first sighting.
    public static func parse(_ output: String) -> [OpenCodeLiveModel] {
        var seen = Set<String>()
        var models: [OpenCodeLiveModel] = []
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let prefix = String(parts[0])
            let modelID = String(parts[1]).trimmingCharacters(in: .whitespaces)
            guard supportedPrefixes.contains(prefix), !modelID.isEmpty else { continue }
            let qualifiedID = prefix + "/" + modelID
            guard seen.insert(qualifiedID).inserted else { continue }
            models.append(OpenCodeLiveModel(
                qualifiedID: qualifiedID, providerPrefix: prefix, modelID: modelID,
                displayName: modelID, isFree: modelID.hasSuffix("-free"),
            ))
        }
        return models.sorted { $0.qualifiedID < $1.qualifiedID }
    }

    /// The environment of one OpenCode account: the same isolated home the account's tiles use. A
    /// start decides with the models *this* account really has, not with the user's own login
    /// (review 7, open question 3).
    public static func accountEnvironment(
        home: URL, configHome: URL?, base: [String: String],
    ) -> [String: String] {
        var request = OpenCodeLaunchRequest(
            mode: .worker(prompt: "models", session: nil), workingDirectory: home, home: home, model: nil,
        )
        request.configHome = configHome
        return OpenCodeLaunchPlanner.environment(request, model: nil, base: base)
    }

    /// Lists the models of one account by running the CLI in that account's environment. The list
    /// follows the account's own login and enabled providers; the caller's home stays out.
    ///
    /// `--standalone` keeps the read one-shot: without it the CLI starts the home's *managed*
    /// background service, which outlives the command and is used by nothing (8 orphaned
    /// `serve --service` processes on the development Mac, 3.11.2026). The private server reads the
    /// same home, login and cache, so the list is unchanged.
    public static func live(
        home: URL, configHome: URL?, base: [String: String] = ProcessInfo.processInfo.environment,
    ) -> Listing {
        {
            await Task.detached(priority: .utility) {
                guard let executable = OpenCodeExecutableLocator.locate(environment: base) else { return nil }
                let process = Process()
                process.executableURL = executable
                process.arguments = ["models", "--standalone"]
                process.environment = accountEnvironment(home: home, configHome: configHome, base: base)
                process.currentDirectoryURL = home
                let stdout = Pipe()
                process.standardOutput = stdout
                // Nothing reads stderr; a pipe there only held descriptors (TC#120).
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    try? stdout.fileHandleForReading.close()
                    try? stdout.fileHandleForWriting.close()
                    return nil
                }
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                try? stdout.fileHandleForReading.close()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return nil }
                return String(data: data, encoding: .utf8)
            }.value
        }
    }
}
