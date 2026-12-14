import AntigravityAdapter
import CodexAPI
import Foundation

/// Reads live quota windows for one Google AI / Antigravity CLI account via `agy usage`.
public struct AntigravityUsageReader: CodexUsageReading {
    private let probe: @Sendable () async -> AntigravityAuthState

    public init(isolatedHome: URL?) {
        self.init(probe: {
            await Task.detached(priority: .utility) {
                AntigravityCLIProbe.readUsage(isolatedHome: isolatedHome)
            }.value
        })
    }

    init(probe: @escaping @Sendable () async -> AntigravityAuthState) {
        self.probe = probe
    }

    public func readUsage() async throws -> CodexUsageSnapshot {
        switch await probe() {
        case let .signedIn(report):
            return Self.snapshot(report)
        case .signedOut:
            throw CodexUsageReadError.authenticationRequired(
                message: "Antigravity CLI ist nicht angemeldet. Bitte `agy` starten und anmelden.",
            )
        case .cliMissing:
            throw AntigravityUsageError.unavailable("Antigravity CLI (`agy`) ist nicht installiert.")
        case let .unreadable(reason):
            throw AntigravityUsageError.unavailable(reason)
        }
    }

    public func waitForUsageUpdate(timeout: Duration) async -> Bool {
        try? await Task.sleep(for: timeout)
        return false
    }

    static func snapshot(_ report: AntigravityUsageReport) -> CodexUsageSnapshot {
        let primary = report.geminiFiveHour.map {
            CodexUsageWindow(
                usedPercent: $0.usedPercent,
                windowDurationMinutes: $0.durationMinutes,
                resetsAt: $0.resetsAt,
            )
        }
        let secondary = report.geminiWeekly.map {
            CodexUsageWindow(
                usedPercent: $0.usedPercent,
                windowDurationMinutes: $0.durationMinutes,
                resetsAt: $0.resetsAt,
            )
        }
        let extras = report.extraWindows.map { window in
            CodexLabeledUsageWindow(
                label: "\(window.group) · \(window.label)",
                window: CodexUsageWindow(
                    usedPercent: window.usedPercent,
                    windowDurationMinutes: window.durationMinutes,
                    resetsAt: window.resetsAt,
                ),
                countsAsPlanLimit: false,
            )
        }
        return CodexUsageSnapshot(
            limitName: "Google AI · Antigravity",
            plan: "Antigravity",
            primary: primary,
            secondary: secondary,
            source: "Google AI · Antigravity CLI · agy usage",
            fetchedAt: report.fetchedAt,
            staleAt: report.fetchedAt.addingTimeInterval(300),
            extraWindows: extras,
        )
    }
}

private enum AntigravityUsageError: LocalizedError {
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(message): message
        }
    }
}
