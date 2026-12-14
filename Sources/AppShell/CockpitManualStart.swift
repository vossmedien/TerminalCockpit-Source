import CoreDomain

extension CockpitResourceComposition {
    /// Nested resume operations must retain the enclosing user's start admission.
    func withManualStart<Result>(
        _ id: SessionID, perform: () async throws -> Result,
    ) async rethrows -> Result {
        let inserted = manualStarts.insert(id).inserted
        defer {
            if inserted {
                manualStarts.remove(id)
            }
        }
        return try await perform()
    }
}
