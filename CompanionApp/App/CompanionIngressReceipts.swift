import CompanionAPI
import CryptoKit
import Foundation

/// Explicit, read-only device diagnostics. Never includes words, pictures, tokens or key material.
@MainActor
enum CompanionIngressReceipts {
    static func export(_ entries: [OutgoingChat], sync: CompanionSync) {
        guard ProcessInfo.processInfo.arguments.contains("--export-companion-receipts") else { return }
        do {
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
            let root = CompanionAppGroup.containerURL.appendingPathComponent("Library/CompanionDiagnostics")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = CompanionAppGroup.containerURL.appendingPathComponent("companion-chat-outbox.plist")
            let bytes = try Data(contentsOf: file)
            let receipt = Snapshot(
                build: build, recordedAt: Date(), outboxSHA256: SHA256.hash(data: bytes).map {
                    String(format: "%02x", $0)
                }.joined(), entries: entries.map { entry in
                    Entry(
                        id: entry.id, commandID: entry.plannedCommandID, createdAt: entry.plannedAt,
                        uploaded: entry.commandID != nil, uncertain: entry.uploadUncertain,
                        receivedAt: entry.receivedAt,
                        outcome: (sync.results[entry.plannedCommandID] ?? entry.verdict)?.outcome,
                        reason: (sync.results[entry.plannedCommandID] ?? entry.verdict)?.reason,
                    )
                },
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(receipt)
            let baseline = root.appendingPathComponent("baseline-\(build).json")
            if !FileManager.default.fileExists(atPath: baseline.path) {
                try data.write(to: baseline, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            try data.write(
                to: root.appendingPathComponent("latest-\(build).json"),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication],
            )
        } catch {
            // Diagnostic export has no authority to reset, resend or change the original outbox.
        }
    }

    private struct Snapshot: Encodable {
        let build: String
        let recordedAt: Date
        let outboxSHA256: String
        let entries: [Entry]
    }

    private struct Entry: Encodable {
        let id: UUID
        let commandID: UUID
        let createdAt: Date
        let uploaded: Bool
        let uncertain: Bool
        let receivedAt: Date?
        let outcome: CompanionCommandResult.Outcome?
        let reason: CompanionCommandResult.Reason?
    }
}
