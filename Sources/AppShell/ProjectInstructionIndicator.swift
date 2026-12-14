import CockpitInboxFeature
import Foundation
import InstructionFeature
import SwiftUI

struct ProjectInstructionIndicator: View {
    let path: String
    @State private var snapshot = InstructionSnapshot.empty

    var body: some View {
        InstructionIndicatorButton(snapshot: snapshot)
            .task(id: path) {
                snapshot = await InstructionSnapshotLoader.load(projectPath: path)
            }
    }
}
