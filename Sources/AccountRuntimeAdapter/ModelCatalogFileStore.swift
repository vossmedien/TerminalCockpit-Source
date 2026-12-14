import Foundation
import ModelFeature

/// The last model catalog of every account as one small JSON file, so model pickers have their
/// lists right after a launch. A missing or unreadable file is an empty cache, never an error.
public actor ModelCatalogFileStore: ModelCatalogPersisting {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() -> [ModelCatalogSnapshot] {
        guard let data = try? Data(contentsOf: fileURL),
              let snapshots = try? JSONDecoder().decode([ModelCatalogSnapshot].self, from: data)
        else { return [] }
        return snapshots
    }

    public func save(_ snapshots: [ModelCatalogSnapshot]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshots) else { return }
        let manager = FileManager.default
        try? manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: fileURL, options: .atomic)) != nil else { return }
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
