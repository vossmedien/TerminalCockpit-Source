import Foundation
import InstructionFeature

enum InstructionSnapshotLoader {
    static func load(projectPath: String) async -> InstructionSnapshot {
        await Task.detached(priority: .utility) {
            let expanded = (projectPath as NSString).expandingTildeInPath
            let root = URL(fileURLWithPath: expanded, isDirectory: true)
            return InstructionSnapshotBuilder().make(
                projectRoot: root,
                workingDirectory: root,
            )
        }.value
    }

    static func refresh(_ snapshot: InstructionSnapshot) async -> InstructionSnapshot {
        await Task.detached(priority: .utility) {
            InstructionSnapshotBuilder().refresh(snapshot)
        }.value
    }
}
