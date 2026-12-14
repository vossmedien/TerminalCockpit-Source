import Foundation

/// A deliberately narrow request for a folder in the user's existing project hierarchy.
public struct ProjectDirectoryRequest: Equatable, Sendable {
    public let relativePath: String
    public let registerExisting: Bool

    public init(relativePath: String, registerExisting: Bool) {
        self.relativePath = relativePath
        self.registerExisting = registerExisting
    }
}

public struct ProjectDirectoryResult: Equatable, Sendable {
    public let directoryURL: URL
    public let wasCreated: Bool

    public init(directoryURL: URL, wasCreated: Bool) {
        self.directoryURL = directoryURL
        self.wasCreated = wasCreated
    }
}

public protocol ProjectDirectoryCreating: Sendable {
    func create(_ request: ProjectDirectoryRequest) async throws -> ProjectDirectoryResult
    func create(
        _ request: ProjectDirectoryRequest, authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> ProjectDirectoryResult
}

public extension ProjectDirectoryCreating {
    func create(
        _: ProjectDirectoryRequest, authorize _: @escaping @Sendable () throws -> Void,
    ) async throws -> ProjectDirectoryResult {
        throw ProjectDirectoryCreationError.authorizationUnavailable
    }
}

public enum ProjectDirectoryCreationError: LocalizedError, Equatable, Sendable {
    case authorizationUnavailable
    case emptyPath
    case absolutePath
    case invalidPathComponent
    case rootUnavailable
    case existingDirectoryRequiresRegistration
    case pathExistsAsFile
    case escapedRoot
    case nestedRepository

    public var errorDescription: String? {
        switch self {
        case .authorizationUnavailable:
            String(localized: "Die Projektanlage unterstützt keine gebundene Freigabe.", bundle: .main)
        case .emptyPath: String(localized: "Der relative Projektpfad fehlt.", bundle: .main)
        case .absolutePath: String(
                localized: "Bitte einen relativen Pfad innerhalb der Projektstruktur angeben.",
                bundle: .main,
            )
        case .invalidPathComponent: String(
                localized: "Der Projektpfad enthält einen ungültigen Ordnernamen.",
                bundle: .main,
            )
        case .rootUnavailable: String(localized: "Die Projektwurzel ist nicht verfügbar.", bundle: .main)
        case .existingDirectoryRequiresRegistration:
            String(
                localized: "Der Ordner existiert bereits. Bitte ausdrücklich als bestehendes Projekt registrieren.",
                bundle: .main,
            )
        case .pathExistsAsFile: String(localized: "Am Projektpfad liegt bereits eine Datei.", bundle: .main)
        case .escapedRoot: String(localized: "Der Projektpfad verlässt die erlaubte Projektwurzel.", bundle: .main)
        case .nestedRepository:
            String(
                localized: "Der Ordner liegt in einem bestehenden Git-Projekt. Bitte dieses Projekt verwenden.",
                bundle: .main,
            )
        }
    }
}
