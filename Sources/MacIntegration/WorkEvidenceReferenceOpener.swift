import AppKit
import Foundation

/// Opens a source pointer only after a user action. Local files are revealed, never executed.
@MainActor
public struct WorkEvidenceReferenceOpener {
    public enum Destination: Equatable {
        case web(URL)
        case localFile(URL)
    }

    private let workspace: NSWorkspace

    public init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
    }

    public static func destination(for reference: String) -> Destination? {
        // Validate the original pointer: trimming must not hide a leading tab or trailing newline.
        guard reference.utf8.count <= 4096, !containsControls(reference) else { return nil }
        let value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("/"), !value.hasPrefix("//") {
            return .localFile(URL(fileURLWithPath: value))
        }
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              components.user == nil, components.password == nil,
              ![components.host, components.path, components.query, components.fragment]
              .compactMap(\.self).contains(where: containsControls),
              let url = components.url else { return nil }
        switch scheme {
        case "http", "https":
            guard let host = components.host, !host.isEmpty else { return nil }
            return .web(url)
        case "file":
            guard components.host == nil || components.host == "" || components.host == "localhost",
                  components.path.hasPrefix("/"), !components.path.hasPrefix("//"), components.query == nil,
                  components.fragment == nil else { return nil }
            return .localFile(URL(fileURLWithPath: components.path))
        default:
            return nil
        }
    }

    private static func containsControls(_ value: String) -> Bool {
        value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Resolution never checks file existence and never changes work or receipt status.
    public func open(_ reference: String) {
        switch Self.destination(for: reference) {
        case let .web(url): workspace.open(url)
        case let .localFile(url): workspace.activateFileViewerSelecting([url])
        case nil: break
        }
    }
}
