import Foundation
import SessionFeature

struct PendingMemorySelection: Identifiable {
    let id = UUID()
    let session: WorkspaceSession
    let reference: ProjectSessionReference

    var sourceIsActive: Bool {
        reference.status.isActivelyRunning
    }
}
