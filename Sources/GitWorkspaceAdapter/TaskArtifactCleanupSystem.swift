import CockpitInboxFeature
import Foundation
import ProjectFeature

struct TaskArtifactCleanupProbe: Decodable, Sendable {
    let present: Bool?
    let phase: TaskArtifactCleanupPhase?
    let detail: String?
    let volumeUUID: String?
    let freeBytes: UInt64?
    let before: UInt64?
    let after: UInt64?

    func requireReadable() throws {
        guard phase == nil else { throw TaskArtifactCleanupGuard(detail: detail ?? "Objektgrenze ungeklärt.") }
    }
}

struct TaskArtifactCleanupGuard: Error, Sendable {
    let detail: String
    var beforeLaunch = false
}

enum TaskArtifactCleanupSystem {
    private struct Request: Encodable {
        let manifest: TaskArtifactCleanupManifest
        let artifact: TaskArtifactCleanupArtifact
        let action: String
        let registeredAt: TimeInterval
    }

    static func run(
        _ action: String, manifest: TaskArtifactCleanupManifest, artifact: TaskArtifactCleanupArtifact,
        registeredAt: TimeInterval = Date().timeIntervalSince1970,
        authorize: @escaping TaskArtifactCleanupAuthorization = {},
    ) async throws -> TaskArtifactCleanupProbe {
        let payload = try JSONEncoder().encode(Request(
            manifest: manifest, artifact: artifact, action: action, registeredAt: registeredAt,
        ))
        .base64EncodedString()
        let result: GitCommandResult
        if artifact.host == .developmentMac || action == "delivery" {
            result = try await TaskArtifactCleanupProcess.run(
                "/usr/bin/python3", ["-I", "-c", TaskArtifactCleanupPlatformScript.local, payload],
                authorize: authorize,
            )
        } else {
            // SSH executes one quoted argv command on the known host; no shell interpolation of paths/data.
            let remote = ["/usr/bin/python3", "-I", "-c", TaskArtifactCleanupRemoteScript.source, payload]
                .map(shellQuote).joined(separator: " ")
            result = try await TaskArtifactCleanupProcess.run(
                "/usr/bin/ssh", [
                    "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10",
                    "build-host.example.invalid", remote,
                ], timeout: 180, authorize: authorize,
            )
        }
        guard result.status == 0, !result.stdoutTruncated, !result.stderrTruncated else {
            if action == "remove" {
                throw TaskArtifactCleanupError.unknown
            }
            throw TaskArtifactCleanupGuard(detail: "Host-/Werkzeugaufruf nicht bestätigt; Originalobjekt behalten.")
        }
        return try JSONDecoder().decode(TaskArtifactCleanupProbe.self, from: result.stdout)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
