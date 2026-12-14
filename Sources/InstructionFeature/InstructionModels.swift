import Foundation

public enum InstructionSourceScope: String, Hashable, Sendable {
    case global
    case project
    case external
}

public enum InstructionSourceState: String, Hashable, Sendable {
    case loaded
    case changedAfterLoad
    case loadedSourceUnavailable
    case loadedRuntimeOnly
    case expectedNotLoaded
    case detected
    case shadowed

    public var isLoaded: Bool {
        switch self {
        case .loaded, .changedAfterLoad, .loadedSourceUnavailable, .loadedRuntimeOnly: true
        case .expectedNotLoaded, .detected, .shadowed: false
        }
    }

    public var needsAttention: Bool {
        switch self {
        case .changedAfterLoad, .loadedSourceUnavailable, .expectedNotLoaded: true
        case .loaded, .loadedRuntimeOnly, .detected, .shadowed: false
        }
    }
}

public struct InstructionFileSignature: Equatable, Hashable, Sendable {
    public let size: Int64
    public let modifiedAt: Date?

    public init(size: Int64, modifiedAt: Date?) {
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public struct InstructionSource: Identifiable, Equatable, Hashable, Sendable {
    public let path: String
    public let displayPath: String
    public let scope: InstructionSourceScope
    public let state: InstructionSourceState
    public let signature: InstructionFileSignature?

    public var id: String {
        path
    }

    public init(
        path: String,
        displayPath: String,
        scope: InstructionSourceScope,
        state: InstructionSourceState,
        signature: InstructionFileSignature?,
    ) {
        self.path = path
        self.displayPath = displayPath
        self.scope = scope
        self.state = state
        self.signature = signature
    }
}

public struct InstructionRuntimeVerification: Equatable, Sendable {
    public let loadedPaths: [String]
    public let signatures: [String: InstructionFileSignature]
    public let verifiedAt: Date

    public init(
        loadedPaths: [String],
        signatures: [String: InstructionFileSignature],
        verifiedAt: Date,
    ) {
        self.loadedPaths = loadedPaths
        self.signatures = signatures
        self.verifiedAt = verifiedAt
    }
}

public struct InstructionSnapshot: Equatable, Sendable {
    public let projectRoot: String
    public let workingDirectory: String
    public let globalRoot: String?
    public let sources: [InstructionSource]
    public let verification: InstructionRuntimeVerification?
    public let refreshedAt: Date
    public let watchedDirectories: [String]

    public var loadedCount: Int {
        sources.filter(\.state.isLoaded).count
    }

    public var detectedCount: Int {
        sources.count
    }

    public var hasWarning: Bool {
        sources.contains { $0.state.needsAttention }
    }

    public var isRuntimeVerified: Bool {
        verification != nil
    }

    public init(
        projectRoot: String,
        workingDirectory: String,
        globalRoot: String?,
        sources: [InstructionSource],
        verification: InstructionRuntimeVerification?,
        refreshedAt: Date,
        watchedDirectories: [String],
    ) {
        self.projectRoot = projectRoot
        self.workingDirectory = workingDirectory
        self.globalRoot = globalRoot
        self.sources = sources
        self.verification = verification
        self.refreshedAt = refreshedAt
        self.watchedDirectories = watchedDirectories
    }

    public static let empty = InstructionSnapshot(
        projectRoot: "",
        workingDirectory: "",
        globalRoot: nil,
        sources: [],
        verification: nil,
        refreshedAt: .distantPast,
        watchedDirectories: [],
    )
}
