import Foundation
import ProjectFeature

/// What the return path from a remote site knows about a branch the release channel could not verify.
public struct RemoteTipHint: Sendable, Equatable {
    /// The site holding the branch, such as `buildHost` or `lightHost`.
    public let site: String
    /// Why the branch is not here, such as „Branch liegt nur auf lightHost“ or „Rückweg divergiert“.
    public let reason: String

    public init(site: String, reason: String) {
        self.site = site
        self.reason = reason
    }
}

/// Port through which the assembler asks the return path to bring a branch or commit back before it
/// verifies the tip. The adapter (wired in AppShell) owns network and SSH; this module only reads refs.
public protocol ReleaseRemoteTipPreparing: Sendable {
    func prepareTip(branch: String, commit: String) async -> RemoteTipHint?
}

/// The unwired port: prepares nothing and knows nothing, so verification behaves as before.
public struct NoRemoteTipPreparation: ReleaseRemoteTipPreparing {
    public init() {}

    public func prepareTip(branch _: String, commit _: String) async -> RemoteTipHint? {
        nil
    }
}

/// A read-only mirror of a remote worker's branch under `refs/cockpit/remote/<site>/<branch>`.
struct RemoteTipMirror: Equatable {
    static let prefix = "refs/cockpit/remote/"
    let site: String
    let tip: String
}

extension ReleaseCandidateAssembler {
    /// Returns the tip for `branch` that equals `commit`: the local branch when it stands there, otherwise a
    /// mirror whose tip is exactly the requested full commit. Anything else throws, naming site and reason
    /// when the port or a mirror knows them and keeping the former text when neither does.
    func resolveTip(branch: String, commit: String, hint: RemoteTipHint?) async throws -> String {
        let requested = commit.lowercased()
        let local = try await localTip(branch)
        if let local, commit.count >= 7, local.hasPrefix(requested) {
            return local
        }
        let mirrors = try await remoteMirrors(branch)
        if Self.isFullCommit(requested), let match = mirrors.first(where: { $0.tip == requested }) {
            return match.tip
        }
        throw ReleaseChannelError.git(Self.tipFailure(
            branch: branch, commit: commit, local: local, mirrors: mirrors, hint: hint,
        ))
    }

    /// Why a queued entry's branch no longer stands on its commit, or nil when it does. The local branch
    /// decides when it exists; only a branch missing here may be confirmed by a mirror on the full commit.
    func queuedTipFailure(_ entry: ReleaseQueueEntry) async throws -> String? {
        if let local = try await localTip(entry.branch) {
            guard local != entry.commit else { return nil }
            return "\(entry.branch) wurde nach dem Einreihen weiterbewegt (\(local.prefix(8)))"
        }
        let mirrors = try await remoteMirrors(entry.branch)
        guard !mirrors.contains(where: { $0.tip == entry.commit }) else { return nil }
        return "\(entry.branch) ist lokal nicht mehr vorhanden und kein Spiegel steht auf \(entry.commit.prefix(8))"
    }

    func localTip(_ branch: String) async throws -> String? {
        let spec = "refs/heads/\(branch)^{commit}"
        let arguments = ["rev-parse", "--verify", "--quiet", "--end-of-options", spec]
        let result = try await git(arguments, in: store.projectRoot)
        let value = Self.text(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.status == 0 && !value.isEmpty ? value : nil
    }

    /// Lists `refs/cockpit/remote/<site>/<branch>` for every site; a site is one path component.
    func remoteMirrors(_ branch: String) async throws -> [RemoteTipMirror] {
        let result = try await git(
            ["for-each-ref", "--format=%(refname) %(objectname)", RemoteTipMirror.prefix], in: store.projectRoot,
        )
        guard result.status == 0 else { return [] }
        return Self.text(result.stdout).split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count == 2, parts[0].hasPrefix(RemoteTipMirror.prefix) else { return nil }
            let rest = parts[0].dropFirst(RemoteTipMirror.prefix.count)
            guard let slash = rest.firstIndex(of: "/"), rest[rest.index(after: slash)...] == branch[...] else {
                return nil
            }
            return RemoteTipMirror(site: String(rest[..<slash]), tip: String(parts[1]))
        }
    }

    static func isFullCommit(_ commit: String) -> Bool {
        (commit.count == 40 || commit.count == 64) && isCommitSpec(commit)
    }

    /// 7 to 64 ASCII hex digits; anything else never reaches the port.
    static func isCommitSpec(_ commit: String) -> Bool {
        (7 ... 64).contains(commit.count) && commit.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func tipFailure(
        branch: String, commit: String, local: String?, mirrors: [RemoteTipMirror], hint: RemoteTipHint?,
    ) -> String {
        let sites = mirrors.map { "\($0.site) \($0.tip)" }.joined(separator: ", ")
        var text = switch (local, mirrors.isEmpty) {
        case (nil, true):
            "refs/heads/\(branch)^{commit} nicht auflösbar"
        case let (local?, true):
            "\(branch) steht auf \(local), nicht auf \(commit)"
        case (nil, false):
            "Branch \(branch) liegt nur auf \(sites), nicht auf \(commit)"
        case let (local?, false) where mirrors.allSatisfy { $0.tip == local }:
            "\(branch) steht lokal und auf \(mirrors.map(\.site).joined(separator: ", ")) auf \(local), "
                + "nicht auf \(commit)"
        case let (local?, false):
            "Rückweg divergiert für \(branch): lokal \(local), Site \(sites), angefragt \(commit)"
        }
        let requested = commit.lowercased()
        if !isFullCommit(requested), mirrors.contains(where: { $0.tip.hasPrefix(requested) }) {
            text += "; der Spiegel gilt nur für den vollen Commit"
        }
        if let hint {
            text += " (\(hint.site): \(hint.reason))"
        }
        return text
    }
}
