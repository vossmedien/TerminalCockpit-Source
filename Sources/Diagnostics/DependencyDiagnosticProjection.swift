import Foundation

public enum DependencyDiagnosticProjection {
    public static let maximumDependencies = 32
    public static let maximumObservations = 256

    /// Only requested scopes appear. Missing, stale and contradictory evidence cannot become availability.
    public static func project(
        requested: [DependencyDiagnosticKey], observations: [DependencyDiagnosticObservation], now: Date,
    ) -> DependencyDiagnosticSnapshot {
        var seen = Set<DependencyDiagnosticKey>()
        let keys = requested.filter { seen.insert($0).inserted }
        let inputs = Array(observations.prefix(maximumObservations))
        let rows = keys.prefix(maximumDependencies).map { key in
            observations.count > maximumObservations
                ? unknown(key, reason: .incompleteObservations)
                : row(for: key, observations: inputs.filter { $0.key == key }, now: now)
        }
        return .init(
            capturedAt: now, rows: rows,
            isTruncated: keys.count > maximumDependencies || observations.count > inputs.count,
        )
    }

    private static func row(
        for key: DependencyDiagnosticKey, observations: [DependencyDiagnosticObservation], now: Date,
    ) -> DependencyDiagnosticRow {
        guard validScope(key.scopeID), now.timeIntervalSince1970.isFinite else {
            return unknown(key, reason: .invalidObservation)
        }
        guard let latest = observations.max(by: { $0.observedAt < $1.observedAt }) else {
            return unknown(key, reason: .missingObservation)
        }
        guard latest.observedAt.timeIntervalSince1970.isFinite, latest.expiresAt.timeIntervalSince1970.isFinite,
              latest.observedAt <= now, latest.expiresAt >= latest.observedAt else {
            return unknown(key, reason: .invalidObservation)
        }
        guard !observations.contains(where: { $0.observedAt == latest.observedAt && $0 != latest }) else {
            return unknown(key, reason: .conflictingObservations)
        }
        guard latest.expiresAt >= now else {
            return .init(
                key: key, state: .unknown, source: latest.source, reason: .staleObservation,
                observedAt: latest.observedAt, expiresAt: latest.expiresAt,
            )
        }
        return .init(
            key: key, state: latest.state, source: latest.source, reason: latest.reason,
            observedAt: latest.observedAt, expiresAt: latest.expiresAt,
        )
    }

    private static func unknown(
        _ key: DependencyDiagnosticKey, reason: DependencyDiagnosticReason,
    ) -> DependencyDiagnosticRow {
        .init(key: key, state: .unknown, source: nil, reason: reason, observedAt: nil, expiresAt: nil)
    }

    private static func validScope(_ value: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return !value.isEmpty && value.utf8.count <= 256 && value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
