import Darwin
import Foundation

public enum CodexRuntimePaths {
    public static func canonicalTemporaryDirectory(
        fileManager: FileManager = .default,
    ) -> URL {
        let fallback = fileManager.temporaryDirectory
        return canonicalExistingURL(fallback) ?? fallback
    }

    public static func canonicalExistingURL(_ url: URL) -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let result = buffer.withUnsafeMutableBufferPointer { output in
            url.path.withCString { realpath($0, output.baseAddress) }
        }
        guard result != nil else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        guard let path = String(bytes: bytes, encoding: .utf8) else { return nil }
        return URL(filePath: path, directoryHint: url.hasDirectoryPath ? .isDirectory : .notDirectory)
    }

    public static func isLexicallyCanonicalAbsolutePath(_ value: String) -> Bool {
        guard value.hasPrefix("/"), value.count > 1,
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              !value.hasSuffix("/")
        else {
            return false
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        return components.first?.isEmpty == true
            && components.dropFirst().allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
