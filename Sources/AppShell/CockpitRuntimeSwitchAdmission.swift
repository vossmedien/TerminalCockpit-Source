import Foundation
import PerformanceSupport

/// Carries the one switch intent across native coordinator and session starts, including nil session IDs.
/// Unrelated automatic tasks cannot borrow the admission of a concurrent manual operation.
enum CockpitRuntimeSwitchAdmission {
    @TaskLocal static var userInitiated: Bool?
}

extension CockpitResourceComposition {
    func permitsAutomaticRuntimeSwitch() async -> Bool {
        guard HostMemoryAdmissionPolicy.isEnabled else { return true }
        await refreshHostResources()
        guard !hostReadFailed, let resources = hostStatus?.resources,
              resources.isFresh(at: Date()) else { return false }
        return resources.pressure == .normal
    }
}
