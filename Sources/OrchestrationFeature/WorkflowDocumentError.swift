import Foundation

public enum WorkflowDocumentError: Error, LocalizedError, Equatable, Sendable {
    case tooLarge
    case missingBlock
    case multipleBlocks
    case malformedBlock
    case invalidJSON
    case unsupportedVersion(Int)
    case tooManyItems(String)
    case invalidString(String)
    case duplicateID(String)
    case unknownCriterion(String)
    case unknownDependency(String)
    case cyclicDependencies
    case invalidOwnerSession(String)
    case invalidFileURL
    case unsupportedFileType
    case sourceNotAllowed
    case notRegularFile
    case unreadableFile
    case invalidUTF8

    public var errorDescription: String? {
        switch self {
        case .tooLarge: "Die Workflowquelle überschreitet 256 KiB."
        case .missingBlock: "Die Workflowquelle enthält keinen cockpit-workflow:v1-Block."
        case .multipleBlocks: "Die Workflowquelle muss genau einen cockpit-workflow:v1-Block enthalten."
        case .malformedBlock: "Die Begrenzungen des Workflowblocks fehlen oder sind falsch angeordnet."
        case .invalidJSON: "Der Workflowblock entspricht nicht dem erwarteten JSON-Schema."
        case let .unsupportedVersion(version): "Workflow-Schemaversion \(version) wird nicht unterstützt."
        case let .tooManyItems(field): "Der Workflowblock enthält zu viele Einträge in \(field)."
        case let .invalidString(field): "\(field) ist leer oder überschreitet die erlaubte Textlänge."
        case let .duplicateID(id): "Die Workflow-ID \(id) ist mehrfach vorhanden."
        case let .unknownCriterion(id): "Das referenzierte Kriterium \(id) fehlt im Workflowblock."
        case let .unknownDependency(id): "Die referenzierte Aufgabe \(id) fehlt im Workflowblock."
        case .cyclicDependencies: "Die Aufgabenabhängigkeiten enthalten einen Zyklus."
        case let .invalidOwnerSession(id): "Die Session-ID der Aufgabe \(id) ist keine UUID."
        case .invalidFileURL: "Die Workflowquelle muss eine lokale Datei sein."
        case .unsupportedFileType: "Die Workflowquelle muss eine Markdowndatei (.md) sein."
        case .sourceNotAllowed: "Der kanonische Pfad der Workflowquelle ist nicht freigegeben."
        case .notRegularFile: "Die Workflowquelle ist keine reguläre Datei."
        case .unreadableFile: "Die Workflowquelle konnte nicht gelesen werden."
        case .invalidUTF8: "Die Workflowquelle enthält keinen gültigen UTF-8-Text."
        }
    }
}
