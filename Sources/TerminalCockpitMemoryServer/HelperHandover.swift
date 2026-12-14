import CockpitInboxFeature
import CryptoKit
import Darwin
import Foundation
import Security

/// Lets a long-lived stdio helper continue in the build an app install put at its path, without the
/// agent reconnecting. The switch happens at a message boundary with `execv`: the process ID, parent,
/// pipes, working directory, arguments and environment (account, session, delegation inbox) stay the
/// same, so the identity the Cockpit checks is unchanged; only the code becomes the new build's.
/// The client's handshake stays valid because both servers keep no per-connection state; the new
/// image announces `notifications/tools/list_changed` when the tool catalog changed between the builds.
struct HelperHandover {
    static let pendingKey = "TERMINAL_COCKPIT_HELPER_HANDOVER"
    /// The handover format this build writes and reads. A target build must declare exactly this value
    /// under `capabilityKey` in its signed, embedded Info.plist; a build without it (for example a
    /// rollback to an older release) would drop the handed over messages, so it is never executed.
    static let protocolVersion = 1
    static let capabilityKey = "TCHelperHandoverVersion"
    /// Ceiling: unread input travels base64 in the environment, which shares ARG_MAX (1 MiB) with the
    /// arguments. A larger backlog stays in the old process with the HELPER_OUTDATED notice; passing an
    /// unlinked temporary file's descriptor instead would lift the limit.
    static let pendingLimit = 256 * 1024

    /// What the previous image hands over: its unread messages, whether the client finished the
    /// initialize handshake (only then may the new image send a notification) and the digest of the
    /// tool catalog the client holds.
    struct Pending: Equatable {
        let messages: Data
        let initialized: Bool
        let catalog: String
    }

    let executable: HelperExecutable
    /// The code requirement of the build this process started from, read at launch: once the file is
    /// replaced, the system would describe the new file instead.
    let requirement: String?
    /// The last file that failed the checks; it is checked again only after the file changes.
    private(set) var declined: HelperExecutable.FileIdentity?

    init(executable: HelperExecutable, requirement: String?) {
        self.executable = executable
        self.requirement = requirement
    }

    static func launched() -> HelperHandover {
        HelperHandover(executable: .running, requirement: launchedRequirement())
    }

    /// `v1.<pid>.<nonce>.<initialized>.<catalog>.<base64>`: the PID binds the value to this very
    /// process, so a child that inherited it by mistake ignores it; the nonce makes every value unique.
    static func encoded(_ pending: Pending, pid: pid_t = getpid()) -> String {
        "v\(protocolVersion).\(pid).\(UUID().uuidString).\(pending.initialized ? 1 : 0).\(pending.catalog)."
            + pending.messages.base64EncodedString()
    }

    /// SHA-256 of the catalog's canonical JSON; equal digests mean the client's tool list still fits.
    static func digest(_ catalog: [[String: Any]]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: catalog, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The input the previous image of this process handed over, removed so children never inherit it.
    static func takePending() -> Pending? {
        guard let value = getenv(pendingKey) else { return nil }
        let parts = String(cString: value).split(separator: ".", omittingEmptySubsequences: false)
        unsetenv(pendingKey)
        guard parts.count == 6, parts[0] == "v\(protocolVersion)", pid_t(parts[1]) == getpid(),
              UUID(uuidString: String(parts[2])) != nil, ["0", "1"].contains(parts[3]),
              let messages = Data(base64Encoded: String(parts[5]))
        else { return nil }
        return Pending(messages: messages, initialized: parts[3] == "1", catalog: String(parts[4]))
    }

    /// Replaces this process with the installed build when its file was replaced by code from the same
    /// signer that declares this handover format. Returns only when that is not possible; the caller
    /// then serves on with the HELPER_OUTDATED notice.
    mutating func continueIfReplaced(_ pending: Pending) {
        guard executable.isReplaced, let path = executable.path, let requirement,
              pending.messages.count <= Self.pendingLimit,
              let checked = HelperExecutable.FileIdentity(path: path), checked != declined
        else { return }
        // The second stat only notices a copy still in progress (the identity then changes and the next
        // message checks again). It is no defence against an attacker: the bundle belongs to the user,
        // and whoever can write it can change the app itself.
        guard Self.accepts(path, requirement: requirement), HelperExecutable.FileIdentity(path: path) == checked else {
            declined = checked
            return
        }
        setenv(Self.pendingKey, Self.encoded(pending), 1)
        let arguments = CommandLine.arguments.map { strdup($0) } + [nil]
        execv(path, arguments)
        unsetenv(Self.pendingKey) // execv returned, so it failed and this image keeps serving
        arguments.forEach { free($0) }
        declined = checked
    }

    /// Strict signature validation against `requirement` plus the declared handover format, both read
    /// from the same validated code object. A half-copied, foreign or older file fails.
    static func accepts(_ path: String, requirement text: String) -> Bool {
        var requirement: SecRequirement?, candidate: SecStaticCode?, information: CFDictionary?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &candidate) == errSecSuccess,
              let candidate,
              SecStaticCodeCheckValidity(
                  candidate, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement,
              ) == errSecSuccess,
              SecCodeCopySigningInformation(candidate, [], &information) == errSecSuccess,
              let plist = (information as? [String: Any])?[kSecCodeInfoPList as String] as? [String: Any]
        else { return false }
        return (plist[capabilityKey] as? NSNumber)?.intValue == protocolVersion
    }

    /// Same signing identifier and the same Apple-anchored team. Nil, and so never a handover, for an
    /// unsigned or ad-hoc signed helper: without a team any local signature would satisfy it.
    static func launchedRequirement() -> String? {
        var code: SecCode?, staticCode: SecStaticCode?, information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(
                  staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information,
              ) == errSecSuccess,
              let signing = information as? [String: Any],
              let identifier = signing[kSecCodeInfoIdentifier as String] as? String,
              let team = signing[kSecCodeInfoTeamIdentifier as String] as? String
        else { return nil }
        let quoted = identifier.replacingOccurrences(of: "\"", with: "")
        return "identifier \"\(quoted)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// Detached children the previous image started (a release run) now belong to this image, which
    /// lost the waiters that reaped them. Ceiling: the first 256 children; more stay zombies until exit.
    static func reapInheritedChildren() {
        var children = [pid_t](repeating: 0, count: 256)
        let count = proc_listchildpids(getpid(), &children, Int32(children.count * MemoryLayout<pid_t>.size))
        for child in children.prefix(Int(max(0, count))) where child > 0 {
            DispatchQueue.global(qos: .utility).async { waitpid(child, nil, 0) }
        }
    }
}
