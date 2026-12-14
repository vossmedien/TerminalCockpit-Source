import CryptoKit
import Foundation
import OrchestrationFeature

/// Reads one explicitly selected source. It does not follow document references or scan directories.
public struct WorkflowDocumentFileReader: WorkflowDocumentReading {
    private let authorizeSource: @Sendable (URL) async -> Bool

    /// The composition root authorizes the resolved source, including any symlink destination.
    public init(authorizeSource: @escaping @Sendable (URL) async -> Bool) {
        self.authorizeSource = authorizeSource
    }

    public func read(at url: URL) async throws -> WorkflowDocumentRead {
        guard url.isFileURL else { throw WorkflowDocumentError.invalidFileURL }
        guard url.pathExtension.lowercased() == "md" else { throw WorkflowDocumentError.unsupportedFileType }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard canonical.pathExtension.lowercased() == "md" else {
            throw WorkflowDocumentError.unsupportedFileType
        }
        guard await authorizeSource(canonical) else { throw WorkflowDocumentError.sourceNotAllowed }
        try Task.checkCancellation()
        let bytes = try readBytes(at: canonical)
        guard let text = String(data: bytes, encoding: .utf8) else { throw WorkflowDocumentError.invalidUTF8 }
        let document = try WorkflowDocumentParser.parse(text)
        let contract = try WorkflowDocumentParser.contractJSONData(in: text)
        let digest = SHA256.hash(data: contract).map { String(format: "%02x", $0) }.joined()
        return WorkflowDocumentRead(document: document, canonicalPath: canonical.path, contentRevision: digest)
    }

    private func readBytes(at url: URL) throws -> Data {
        do {
            let resource = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard resource.isRegularFile == true else { throw WorkflowDocumentError.notRegularFile }
            let maximum = WorkflowDocumentParser.maximumFileBytes
            guard let size = resource.fileSize else { throw WorkflowDocumentError.unreadableFile }
            guard size <= maximum else { throw WorkflowDocumentError.tooLarge }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var bytes = Data()
            while true {
                try Task.checkCancellation()
                let requested = min(16 * 1024, maximum + 1 - bytes.count)
                guard let chunk = try handle.read(upToCount: requested), !chunk.isEmpty else { return bytes }
                bytes.append(chunk)
                guard bytes.count <= maximum else { throw WorkflowDocumentError.tooLarge }
            }
        } catch let error as WorkflowDocumentError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WorkflowDocumentError.unreadableFile
        }
    }
}
