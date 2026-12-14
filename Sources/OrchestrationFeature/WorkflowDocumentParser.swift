import Foundation

public enum WorkflowDocumentParser {
    public static let maximumFileBytes = 256 * 1024
    public static let openingMarker = "<!-- cockpit-workflow:v1 -->"
    public static let closingMarker = "<!-- /cockpit-workflow -->"

    public static func parse(_ text: String) throws -> WorkflowDocument {
        let data = try contractJSONData(in: text)
        let document: WorkflowDocument
        do {
            document = try JSONDecoder().decode(WorkflowDocument.self, from: data)
        } catch {
            throw WorkflowDocumentError.invalidJSON
        }
        try validate(document)
        return document
    }

    /// Preserves every byte between the delimiters, including JSON whitespace, for revision binding.
    public static func contractJSONData(in text: String) throws -> Data {
        guard text.utf8.count <= maximumFileBytes else { throw WorkflowDocumentError.tooLarge }
        let openings = text.components(separatedBy: openingMarker).count - 1
        let closings = text.components(separatedBy: closingMarker).count - 1
        guard openings <= 1, closings <= 1 else { throw WorkflowDocumentError.multipleBlocks }
        guard openings > 0 else { throw WorkflowDocumentError.missingBlock }
        guard let opening = text.range(of: openingMarker), let closing = text.range(of: closingMarker),
              opening.upperBound <= closing.lowerBound else { throw WorkflowDocumentError.malformedBlock }
        return Data(text[opening.upperBound ..< closing.lowerBound].utf8)
    }
}
