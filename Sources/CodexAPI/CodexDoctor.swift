import Foundation

public enum CodexDoctorStatus: Equatable, Sendable {
    case ok
    case warning
    case fail
    case unknown
}

public struct CodexDoctorCheck: Equatable, Identifiable, Sendable {
    public let id: String
    public let category: String
    public let status: CodexDoctorStatus
    public let summary: String
    public let remediation: String?
    public let durationMilliseconds: Int

    public init(
        id: String,
        category: String,
        status: CodexDoctorStatus,
        summary: String,
        remediation: String?,
        durationMilliseconds: Int,
    ) {
        self.id = id
        self.category = category
        self.status = status
        self.summary = summary
        self.remediation = remediation
        self.durationMilliseconds = durationMilliseconds
    }
}

public struct CodexDoctorReport: Equatable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let overallStatus: CodexDoctorStatus
    public let codexVersion: String
    public let processExitStatus: Int32
    public let fetchedAt: Date
    public let checks: [CodexDoctorCheck]

    public init(
        schemaVersion: Int,
        generatedAt: String,
        overallStatus: CodexDoctorStatus,
        codexVersion: String,
        processExitStatus: Int32,
        fetchedAt: Date,
        checks: [CodexDoctorCheck],
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.overallStatus = overallStatus
        self.codexVersion = codexVersion
        self.processExitStatus = processExitStatus
        self.fetchedAt = fetchedAt
        self.checks = checks
    }
}

public enum CodexDoctorFailure: Error, Equatable, LocalizedError, Sendable {
    case executableChanged
    case invalidReport
    case outputTooLarge
    case profileUnavailable
    case timedOut
    case unexpectedExit
    case unavailable
    case unsafeProfile
    case unsupportedSchema

    public var errorDescription: String? {
        switch self {
        case .executableChanged:
            String(localized: "Die Codex-CLI wurde während des Systemchecks ausgetauscht.", bundle: .main)
        case .invalidReport:
            String(localized: "Codex hat keinen gültigen redigierten Systembericht geliefert.", bundle: .main)
        case .outputTooLarge:
            String(localized: "Der Codex-Systembericht überschreitet die Sicherheitsgrenze.", bundle: .main)
        case .profileUnavailable:
            String(localized: "Das ausgewählte Accountprofil ist nicht verfügbar.", bundle: .main)
        case .timedOut:
            String(localized: "Der Codex-Systemcheck hat das Zeitlimit überschritten.", bundle: .main)
        case .unexpectedExit:
            String(localized: "Die Codex-CLI hat den Systemcheck unerwartet beendet.", bundle: .main)
        case .unavailable:
            String(localized: "Der Codex-Systemcheck ist momentan nicht verfügbar.", bundle: .main)
        case .unsafeProfile:
            String(localized: "Das isolierte Accountprofil konnte nicht sicher geprüft werden.", bundle: .main)
        case .unsupportedSchema:
            String(
                localized: "Diese Codex-Version verwendet ein noch nicht unterstütztes Berichtsformat.",
                bundle: .main,
            )
        }
    }
}
