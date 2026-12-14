import AppKit
import Foundation

@MainActor
public struct ProjectExternalOpener {
    private let workspace: NSWorkspace

    public init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
    }

    public func revealInFinder(_ projectURL: URL) {
        workspace.activateFileViewerSelecting([projectURL])
    }

    public func open(_ projectURL: URL, in applicationURL: URL?) async throws {
        guard let applicationURL else {
            workspace.open(projectURL)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        try await workspace.open(
            [projectURL],
            withApplicationAt: applicationURL,
            configuration: configuration,
        )
    }
}
