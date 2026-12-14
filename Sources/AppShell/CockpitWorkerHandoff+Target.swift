import CoreDomain
import Foundation
import PersistenceAPI

extension CockpitRootView {
    /// A just-launched runtime needs a moment before its process revision exists. Bind only once it
    /// does (bounded), so a fast start does not read as a conflicting plan.
    func settledNativeInstructionTarget(
        _ session: WorkspaceSession, attempts: Int = 40,
    ) async -> NativeInstructionTarget {
        var target = await nativeInstructionTarget(session)
        var remaining = attempts
        while target.runtimeRevision?.isEmpty != false, remaining > 0 {
            try? await Task.sleep(for: .milliseconds(250))
            target = await nativeInstructionTarget(session)
            remaining -= 1
        }
        return target
    }
}
