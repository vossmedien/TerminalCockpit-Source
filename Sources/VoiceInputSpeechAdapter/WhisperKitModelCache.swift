import Foundation

enum WhisperKitModelCache {
    static let repository = "argmaxinc/whisperkit-coreml"
    static let modelRevision = "97a5bf9bbc74c7d9c12c755d04dea59e672e3808"
    static let tokenizerRevision = "06f233fe06e710322aca913c1bc4249a0d71fce1"
    static let modelFilePaths = [
        "config.json",
        "generation_config.json",
        "AudioEncoder.mlmodelc/analytics/coremldata.bin",
        "AudioEncoder.mlmodelc/coremldata.bin",
        "AudioEncoder.mlmodelc/metadata.json",
        "AudioEncoder.mlmodelc/model.mil",
        "AudioEncoder.mlmodelc/weights/weight.bin",
        "MelSpectrogram.mlmodelc/analytics/coremldata.bin",
        "MelSpectrogram.mlmodelc/coremldata.bin",
        "MelSpectrogram.mlmodelc/metadata.json",
        "MelSpectrogram.mlmodelc/model.mil",
        "MelSpectrogram.mlmodelc/weights/weight.bin",
        "TextDecoder.mlmodelc/analytics/coremldata.bin",
        "TextDecoder.mlmodelc/coremldata.bin",
        "TextDecoder.mlmodelc/metadata.json",
        "TextDecoder.mlmodelc/model.mil",
        "TextDecoder.mlmodelc/weights/weight.bin",
    ]

    static func cachedModelFolder(in base: URL, modelIdentifier: String) -> URL? {
        guard modelIdentifier.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        let candidate = modelRepositoryRoot(in: base)
            .appending(path: "openai_whisper-\(modelIdentifier)", directoryHint: .isDirectory)
        guard modelFilePaths.allSatisfy({ hasRegularFile(candidate.appending(path: $0)) }) else {
            return nil
        }
        return candidate
    }

    static func validateModel(at modelFolder: URL) throws {
        let metadataRoot = modelFolder.deletingLastPathComponent()
            .appending(path: ".cache/huggingface/download", directoryHint: .isDirectory)
            .appending(path: modelFolder.lastPathComponent, directoryHint: .isDirectory)
        try validateMetadata(
            contentRoot: modelFolder,
            metadataRoot: metadataRoot,
            paths: modelFilePaths,
            revision: modelRevision,
        )
    }

    static func validateTokenizer(in base: URL) throws {
        let contentRoot = base
            .appending(path: "models/openai/whisper-large-v3", directoryHint: .isDirectory)
        let metadataRoot = contentRoot
            .appending(path: ".cache/huggingface/download", directoryHint: .isDirectory)
        try validateMetadata(
            contentRoot: contentRoot,
            metadataRoot: metadataRoot,
            paths: ["config.json", "tokenizer.json", "tokenizer_config.json"],
            revision: tokenizerRevision,
        )
    }

    private static func modelRepositoryRoot(in base: URL) -> URL {
        base.appending(path: "models/argmaxinc/whisperkit-coreml", directoryHint: .isDirectory)
    }

    private static func validateMetadata(
        contentRoot: URL,
        metadataRoot: URL,
        paths: [String],
        revision: String,
    ) throws {
        for path in paths {
            let content = contentRoot.appending(path: path)
            let metadata = metadataRoot.appending(path: "\(path).metadata")
            guard hasRegularFile(content),
                  hasRegularFile(metadata),
                  try metadataRevision(at: metadata) == revision
            else {
                throw LocalVoiceTranscriptionError.untrustedModel
            }
        }
    }

    private static func metadataRevision(at url: URL) throws -> String {
        let metadata = try String(contentsOf: url, encoding: .utf8)
        return metadata.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    private static func hasRegularFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }
}
