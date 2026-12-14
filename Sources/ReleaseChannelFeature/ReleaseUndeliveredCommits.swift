import Foundation
import ProjectFeature

public enum ReleaseUndeliveredCommits {
    /// One delivered candidate: its label, the revision it built and the base ref it started from.
    public struct Delivery: Codable, Equatable, Sendable {
        public var label: String
        public var head: String
        public var baseRef: String
        public var installedRevision: String?

        public init(label: String, head: String, baseRef: String) {
            self.label = label
            self.head = head
            self.baseRef = baseRef
        }
    }

    /// The channel's candidate when it is delivered and names a valid revision and base ref.
    public static func delivered(_ state: ReleaseChannelState) -> Delivery? {
        guard let candidate = state.candidate, candidate.phase == .delivered,
              let head = candidate.build?.builtHead ?? candidate.deliveredRevision else { return nil }
        var delivery = Delivery(label: candidate.label, head: head, baseRef: candidate.baseRef)
        delivery.installedRevision = candidate.deliveredRevision ?? head
        return valid(delivery)
    }

    static func valid(_ delivery: Delivery?) -> Delivery? {
        delivery.flatMap { isRevision($0.head) && isRef($0.baseRef) ? $0 : nil }
    }

    public static func count(
        store: ReleaseChannelStore, state: ReleaseChannelState, executor: any GitCommandExecuting,
    ) async -> Int? {
        await count(store: store, delivery: delivered(state), executor: executor)
    }

    /// Reads only: `git rev-list --count <head>..<baseRef>` in the project folder.
    public static func count(
        store: ReleaseChannelStore, delivery: Delivery?, executor: any GitCommandExecuting,
    ) async -> Int? {
        guard let delivery = valid(delivery) else { return nil }
        let request = GitCommandRequest(
            directory: store.projectRoot,
            arguments: ["rev-list", "--count", "--end-of-options", "\(delivery.head)..\(delivery.baseRef)"],
            timeout: 30,
        )
        guard let result = try? await executor.execute(request), result.status == 0 else { return nil }
        let text = String(bytes: result.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.flatMap(Int.init)
    }

    static func isRevision(_ value: String) -> Bool {
        (7 ... 64).contains(value.count) && value.allSatisfy(\.isHexDigit)
    }

    static func isRef(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-") && !value.contains("..")
            && value.allSatisfy { $0.isASCII && !$0.isWhitespace }
    }
}
