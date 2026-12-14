import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// File-backed release channel of one repository. The record lives in the repository's shared Git
/// directory (`<git-common-dir>/terminal-cockpit-release/state.json`), so every worktree, the MCP
/// helper, the app and `Scripts/release-lease-check.py` read one state. Writers serialize through an
/// advisory `flock` on `state.lock` and replace the file atomically; readers take the shared lock.
/// Ceiling: advisory locking only binds cooperating clients; a process that ignores the lock can
/// still write. A daemon-owned store would be the upgrade path if that ever matters.
public struct ReleaseChannelStore: Sendable {
    public static let directoryName = "terminal-cockpit-release"

    public let projectRoot: URL
    public let directory: URL

    public init(projectRoot: URL, directory: URL) {
        self.projectRoot = projectRoot
        self.directory = directory
    }

    /// Resolves the main project folder and shared Git directory for any folder inside a checkout
    /// or linked worktree, reading Git's own files (`.git`, `gitdir:`, `commondir`) only.
    public static func locate(_ folder: URL) throws -> ReleaseChannelStore {
        let common = try commonGitDirectory(from: folder.standardizedFileURL.resolvingSymlinksInPath())
        let root = common.lastPathComponent == ".git" ? common.deletingLastPathComponent() : common
        return ReleaseChannelStore(
            projectRoot: root.standardizedFileURL,
            directory: common.appendingPathComponent(directoryName, isDirectory: true),
        )
    }

    public var stateURL: URL {
        directory.appendingPathComponent("state.json")
    }

    public var candidatesDirectory: URL {
        directory.appendingPathComponent("candidates", isDirectory: true)
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: stateURL.path)
    }

    public func read() throws -> ReleaseChannelState {
        try locked(LOCK_SH) { try load() }
    }

    /// Applies `body` under the exclusive lock and writes the state only when `body` returns.
    public func mutate<T>(_ body: (inout ReleaseChannelState) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try locked(LOCK_EX) {
            var state = try load()
            let value = try body(&state)
            try save(state)
            return value
        }
    }

    /// Like `mutate`, but leaves the on-disk state untouched if the verified transition changed no state. A
    /// repeated delivery observation must not refresh timestamps or create a second atomic replacement.
    public func mutateIfChanged<T>(_ body: (inout ReleaseChannelState) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try locked(LOCK_EX) {
            var state = try load()
            let previous = state
            let value = try body(&state)
            if state != previous {
                try save(state)
            }
            return value
        }
    }

    private func load() throws -> ReleaseChannelState {
        let data: Data
        do {
            data = try Data(contentsOf: stateURL)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return ReleaseChannelState()
        } catch {
            throw ReleaseChannelError.storeUnavailable(stateURL.path)
        }
        do { return try Self.decoder.decode(ReleaseChannelState.self, from: data) }
        catch { throw ReleaseChannelError.corruptState(stateURL.path) }
    }

    private func save(_ state: ReleaseChannelState) throws {
        let data = try Self.encoder.encode(state)
        try data.write(to: stateURL, options: .atomic)
    }

    private func locked<T>(_ mode: Int32, _ body: () throws -> T) throws -> T {
        if mode == LOCK_SH, !FileManager.default.fileExists(atPath: directory.path) {
            return try body()
        }
        let path = directory.appendingPathComponent("state.lock").path
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw ReleaseChannelError.storeUnavailable(path) }
        defer { close(descriptor) }
        guard flock(descriptor, mode) == 0 else { throw ReleaseChannelError.storeUnavailable(path) }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static func commonGitDirectory(from folder: URL) throws -> URL {
        var current = folder
        while true {
            let marker = current.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory) {
                return isDirectory.boolValue ? marker : try linkedCommonDirectory(marker)
            }
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { throw ReleaseChannelError.notARepository(folder.path) }
            current = parent
        }
    }

    private static func linkedCommonDirectory(_ marker: URL) throws -> URL {
        let text = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
        guard let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:") else {
            throw ReleaseChannelError.notARepository(marker.path)
        }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let gitDirectory = URL(fileURLWithPath: path, relativeTo: marker.deletingLastPathComponent())
            .standardizedFileURL
        let pointer = gitDirectory.appendingPathComponent("commondir")
        guard let common = try? String(contentsOf: pointer, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !common.isEmpty else { return gitDirectory }
        return URL(fileURLWithPath: common, relativeTo: gitDirectory.appendingPathComponent("x"))
            .standardizedFileURL.resolvingSymlinksInPath()
    }
}

/// Versioned per-project settings in `.cockpit/release.json` of the main project folder.
public struct ReleaseChannelConfiguration: Codable, Equatable, Sendable {
    public static let relativePath = ".cockpit/release.json"

    /// The ref every candidate starts from. Without an explicit `base` in the file it is the repository's
    /// default branch, resolved by `ReleaseCandidateAssembler.resolvedConfiguration()`.
    public var base = "origin/main"
    /// True when `.cockpit/release.json` names `base`; then no default-branch detection runs.
    public var baseIsExplicit = false
    public var candidateBranchPrefix = "release/candidate-"
    /// The project's own release command, run by `/bin/zsh -c` in the candidate worktree.
    public var buildCommand: String?
    public var leaseMinutes = 30
    /// Optional command printing the installed build number; it sets the default candidate label.
    public var installedBuildCommand: String?
    /// When true, `release-lease-check.py` also refuses builds while nobody holds the lease.
    public var requireLease = false
    /// The project's quick gates (TC#240). Set, a candidate takes only entries with a green receipt for
    /// exactly their commit; missing, every queued entry counts as before and shows „ohne Gate“.
    public var gateCommand: String?

    public init() {}

    enum CodingKeys: String, CodingKey {
        case base, candidateBranchPrefix, buildCommand, leaseMinutes, installedBuildCommand, requireLease
        case gateCommand
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let explicit = try values.decodeIfPresent(String.self, forKey: .base) {
            base = explicit
            baseIsExplicit = true
        }
        candidateBranchPrefix = try values.decodeIfPresent(String.self, forKey: .candidateBranchPrefix)
            ?? candidateBranchPrefix
        buildCommand = try values.decodeIfPresent(String.self, forKey: .buildCommand)
        leaseMinutes = try values.decodeIfPresent(Int.self, forKey: .leaseMinutes) ?? leaseMinutes
        installedBuildCommand = try values.decodeIfPresent(String.self, forKey: .installedBuildCommand)
        requireLease = try values.decodeIfPresent(Bool.self, forKey: .requireLease) ?? requireLease
        gateCommand = try values.decodeIfPresent(String.self, forKey: .gateCommand)
    }

    /// A blank `gateCommand` names no gate, so it cannot block every entry by accident.
    public var requiresGate: Bool {
        !(gateCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Writes `base` only when it was explicit, so a round trip keeps default-branch detection on.
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if baseIsExplicit {
            try values.encode(base, forKey: .base)
        }
        try values.encode(candidateBranchPrefix, forKey: .candidateBranchPrefix)
        try values.encodeIfPresent(buildCommand, forKey: .buildCommand)
        try values.encode(leaseMinutes, forKey: .leaseMinutes)
        try values.encodeIfPresent(installedBuildCommand, forKey: .installedBuildCommand)
        try values.encode(requireLease, forKey: .requireLease)
        try values.encodeIfPresent(gateCommand, forKey: .gateCommand)
    }

    public static func load(projectRoot: URL) throws -> ReleaseChannelConfiguration {
        let url = projectRoot.appendingPathComponent(relativePath)
        guard let data = try? Data(contentsOf: url) else { return ReleaseChannelConfiguration() }
        do {
            let configuration = try JSONDecoder().decode(ReleaseChannelConfiguration.self, from: data)
            guard (5 ... 240).contains(configuration.leaseMinutes), !configuration.base.isEmpty else {
                throw ReleaseChannelError.invalidConfiguration(url.path)
            }
            return configuration
        } catch {
            throw ReleaseChannelError.invalidConfiguration(url.path)
        }
    }
}
