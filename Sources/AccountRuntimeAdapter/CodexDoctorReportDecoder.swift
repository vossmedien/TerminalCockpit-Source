import CodexAPI
import CodexRuntime
import Foundation

struct CodexDoctorReportDecoder: Sendable {
    private static let maximumChecks = 256
    private static let supportedSchemaVersion = 1

    private let redactor = CodexDoctorOutputRedactor()

    func decode(_ output: CodexProcessOutput) throws -> CodexDoctorReport {
        let wire = try decodeWireReport(output.stdout)
        try validate(wire)
        let checks = try wire.checks.map { key, check in
            guard key == check.id,
                  isSafeIdentifier(check.id, maximumLength: 120),
                  isSafeIdentifier(check.category, maximumLength: 80),
                  !check.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw CodexDoctorFailure.invalidReport
            }
            return CodexDoctorCheck(
                id: check.id,
                category: check.category,
                status: status(check.status),
                summary: sanitizedText(check.summary, maximumLength: 512),
                remediation: sanitizedOptionalText(check.remediation, maximumLength: 1024),
                durationMilliseconds: max(0, min(check.durationMs, 600_000)),
            )
        }.sorted(by: orderedChecks)

        return CodexDoctorReport(
            schemaVersion: wire.schemaVersion,
            generatedAt: sanitizedText(wire.generatedAt, maximumLength: 120),
            overallStatus: status(wire.overallStatus),
            codexVersion: sanitizedText(wire.codexVersion, maximumLength: 80),
            processExitStatus: output.status,
            fetchedAt: Date(),
            checks: checks,
        )
    }
}

private extension CodexDoctorReportDecoder {
    struct WireReport: Decodable {
        let schemaVersion: Int
        let generatedAt: String
        let overallStatus: String
        let codexVersion: String
        let checks: [String: WireCheck]
    }

    struct WireCheck: Decodable {
        let id: String
        let category: String
        let status: String
        let summary: String
        let remediation: String?
        let durationMs: Int
    }

    func decodeWireReport(_ data: Data) throws -> WireReport {
        do {
            return try JSONDecoder().decode(WireReport.self, from: data)
        } catch {
            throw CodexDoctorFailure.invalidReport
        }
    }

    func validate(_ wire: WireReport) throws {
        guard wire.schemaVersion == Self.supportedSchemaVersion else {
            throw CodexDoctorFailure.unsupportedSchema
        }
        guard !wire.generatedAt.isEmpty,
              !wire.codexVersion.isEmpty,
              wire.checks.count <= Self.maximumChecks
        else {
            throw CodexDoctorFailure.invalidReport
        }
    }

    func status(_ rawValue: String) -> CodexDoctorStatus {
        switch rawValue {
        case "ok": .ok
        case "warning": .warning
        case "fail": .fail
        default: .unknown
        }
    }

    func sanitizedOptionalText(_ value: String?, maximumLength: Int) -> String? {
        guard let value else { return nil }
        let result = sanitizedText(value, maximumLength: maximumLength)
        return result.isEmpty ? nil : result
    }

    func sanitizedText(_ value: String, maximumLength: Int) -> String {
        let redacted = redactor.redact(value)
        let withoutControls = redacted.components(separatedBy: .controlCharacters).joined(separator: " ")
        let normalized = withoutControls
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(normalized.prefix(maximumLength))
    }

    func isSafeIdentifier(_ value: String, maximumLength: Int) -> Bool {
        guard !value.isEmpty, value.count <= maximumLength else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return value.unicodeScalars.allSatisfy(allowed.contains)
    }

    func orderedChecks(_ lhs: CodexDoctorCheck, _ rhs: CodexDoctorCheck) -> Bool {
        let leftRank = statusRank(lhs.status)
        let rightRank = statusRank(rhs.status)
        if leftRank != rightRank {
            return leftRank < rightRank
        }
        return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
    }

    func statusRank(_ status: CodexDoctorStatus) -> Int {
        switch status {
        case .fail: 0
        case .warning: 1
        case .unknown: 2
        case .ok: 3
        }
    }
}

private struct CodexDoctorOutputRedactor: Sendable {
    func redact(_ value: String) -> String {
        var result = value.replacingOccurrences(of: NSHomeDirectory(), with: "$HOME")
        for rule in Self.rules {
            result = result.replacingOccurrences(
                of: rule.pattern,
                with: rule.replacement,
                options: [.regularExpression, .caseInsensitive],
            )
        }
        return result
    }

    private static let rules: [(pattern: String, replacement: String)] = [
        (#"\bsk-[A-Za-z0-9_-]{12,}\b"#, "<redacted-api-key>"),
        (#"\bBearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted>"),
        (#"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#, "<redacted-jwt>"),
        (#"\b[A-Z0-9]{4}-[A-Z0-9]{4,8}\b"#, "<redacted-device-code>"),
        (#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, "<redacted-email>"),
        (
            #"\"(?:access_token|refresh_token|id_token|device_code|client_secret|password|api_key)\"\s*:\s*\"[^\"]+\""#,
            "\"secret\":\"<redacted>\"",
        ),
    ]
}
