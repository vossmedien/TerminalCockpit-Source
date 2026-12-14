import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation

struct ProfileProbeState: Sendable {
    let evidence: ProfileProbeEvidence
    let threadID: String
    let accountSignature: AccountSignature
}

struct AccountSignature: Equatable, Sendable {
    let type: String?
    let email: String?
    let plan: String?

    func isDifferentAuthenticatedIdentity(from other: Self) -> Bool {
        guard type != nil,
              other.type != nil,
              let email,
              let otherEmail = other.email
        else { return false }
        return email.localizedCaseInsensitiveCompare(otherEmail) != .orderedSame
    }

    func comparisonStatus(against other: Self) -> String {
        guard type != nil, other.type != nil else { return "unauthenticated" }
        guard let email, let otherEmail = other.email else { return "missing_email" }
        return email.localizedCaseInsensitiveCompare(otherEmail) == .orderedSame
            ? "same_email"
            : "different_email"
    }
}

enum ProfileProbe {
    private struct Metadata {
        let account: AccountReadResult
        let models: ModelListResult?
        let usage: TimestampedRateLimits?
        let tokenUsage: TimestampedTokenUsage?
    }

    static let clientInfo = AppServerClientInfo(
        name: "terminal_cockpit_spike",
        title: "Terminal Cockpit Spike",
        version: "0.0.3",
    )

    static func profile(root: URL, name: String) -> CodexRuntimeProfile {
        let base = root.appending(path: name, directoryHint: .isDirectory)
        let home = base.appending(path: "home", directoryHint: .isDirectory)
        return CodexRuntimeProfile(
            homeDirectory: home,
            sqliteDirectory: home,
            logDirectory: base.appending(path: "logs", directoryHint: .isDirectory),
        )
    }

    static func connect(
        executable: URL,
        executableIdentity: CodexExecutableIdentity,
        profile: CodexRuntimeProfile,
    ) async throws -> CodexAppServerClient {
        try await CodexAppServerClient.connect(
            executableURL: executable,
            profile: profile,
            clientInfo: clientInfo,
            expectedExecutableIdentity: executableIdentity,
        )
    }

    static func start(
        label: String,
        client: CodexAppServerClient,
        profile: CodexRuntimeProfile,
        cwd: URL,
        materializationItem: JSONValue,
    ) async throws -> ProfileProbeState {
        progress(label, "metadata")
        let metadata = try await metadata(client: client)
        progress(label, "materialize")
        let thread = try await materialize(
            client: client,
            cwd: cwd,
            label: label,
            item: materializationItem,
        )
        let threadID = thread.thread.id
        progress(label, "list")
        let listed = try await client.listThreads(.init(
            sourceKinds: ThreadListParams.allSourceKinds,
            cwd: cwd.path,
        ))
        progress(label, "read")
        let read = try await client.readThread(id: threadID, includeTurns: true)
        let initialization = await client.initialization

        return makeState(
            label: label,
            profile: profile,
            metadata: metadata,
            thread: thread,
            listed: listed,
            read: read,
            initializedHome: initialization?.codexHome,
        )
    }

    static func accountSignature(client: CodexAppServerClient) async throws -> AccountSignature {
        try await signature(client.readAccount())
    }

    private static func metadata(client: CodexAppServerClient) async throws -> Metadata {
        try await Metadata(
            account: client.readAccount(),
            models: try? client.listModels(),
            usage: try? client.readRateLimits(),
            tokenUsage: try? client.readTokenUsage(),
        )
    }

    private static func materialize(
        client: CodexAppServerClient,
        cwd: URL,
        label: String,
        item: JSONValue,
    ) async throws -> ThreadOperationResult {
        let started = try await client.startThread(cwd: cwd, timeout: .seconds(90))
        try await client.injectItems(
            threadID: started.thread.id,
            items: [item],
            timeout: .seconds(90),
        )
        try await client.setThreadName(
            threadID: started.thread.id,
            name: "M0.3 \(label)",
            timeout: .seconds(90),
        )
        return started
    }

    private static func makeState(
        label: String,
        profile: CodexRuntimeProfile,
        metadata: Metadata,
        thread: ThreadOperationResult,
        listed: ThreadListResult,
        read: ThreadReadResult,
        initializedHome: String?,
    ) -> ProfileProbeState {
        ProfileProbeState(
            evidence: ProfileProbeEvidence(
                profile: label,
                initializedHomeMatches: initializedHome == profile.homeDirectory.path,
                credentialsPrivate: false,
                accountTypePresent: metadata.account.account?.type
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty == false,
                authenticated: metadata.account.account != nil,
                modelCount: metadata.models?.data.count ?? 0,
                defaultModelCount: metadata.models?.data.filter(\.isDefault).count ?? 0,
                usage: metadata.usage.map(usageEvidence),
                tokenUsage: metadata.tokenUsage.map(tokenUsageEvidence),
                ownThreadListed: listed.data.contains { $0.id == thread.thread.id },
                threadRead: read.thread.id == thread.thread.id,
                instructionSourceCount: thread.instructionSources.count,
            ),
            threadID: thread.thread.id,
            accountSignature: signature(metadata.account),
        )
    }

    private static func progress(_ label: String, _ step: String) {
        FileHandle.standardError.write(Data("[M0.3] \(label): \(step)\n".utf8))
    }

    private static func signature(_ result: AccountReadResult) -> AccountSignature {
        AccountSignature(
            type: result.account?.type,
            email: result.account?.email,
            plan: result.account?.planType,
        )
    }

    private static func usageEvidence(_ usage: TimestampedRateLimits) -> UsageProbeEvidence {
        UsageProbeEvidence(
            source: usage.source,
            fetchedAt: usage.fetchedAt,
            staleAt: usage.staleAt,
            freshAtFetch: usage.freshness(at: usage.fetchedAt) == .fresh,
            staleAfterDeadline: usage.freshness(at: usage.staleAt.addingTimeInterval(1)) == .stale,
            bucketCount: usage.value.rateLimitsByLimitId?.count ?? 1,
            hasPrimaryWindow: usage.value.rateLimits.primary != nil,
        )
    }

    private static func tokenUsageEvidence(_ usage: TimestampedTokenUsage) -> TokenUsageProbeEvidence {
        let summary = usage.value.summary
        let metrics = [
            summary.lifetimeTokens,
            summary.peakDailyTokens,
            summary.longestRunningTurnSec,
            summary.currentStreakDays,
            summary.longestStreakDays,
        ]
        return TokenUsageProbeEvidence(
            source: usage.source,
            fetchedAt: usage.fetchedAt,
            staleAt: usage.staleAt,
            freshAtFetch: usage.freshness(at: usage.fetchedAt) == .fresh,
            staleAfterDeadline: usage.freshness(at: usage.staleAt.addingTimeInterval(1)) == .stale,
            availableSummaryMetricCount: metrics.compactMap(\.self).count,
            dailyBucketCount: usage.value.dailyUsageBuckets?.count,
        )
    }
}
