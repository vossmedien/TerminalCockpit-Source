import Foundation
import OrchestrationRuntimeAdapter

/// This personal cockpit follows the configured canonical projects boundary, including symlink destinations.
enum AppWorkflowDocuments {
    static let reader = WorkflowDocumentFileReader { url in
        let configured = UserDefaults.standard.string(forKey: "cockpit.sidebar.projects-root") ?? ""
        let fallback = "/Users/Shared/Projects"
        let root = URL(fileURLWithPath: configured.isEmpty ? fallback : configured)
            .standardizedFileURL.resolvingSymlinksInPath().path
        return url.path.hasPrefix(root + "/")
    }
}
