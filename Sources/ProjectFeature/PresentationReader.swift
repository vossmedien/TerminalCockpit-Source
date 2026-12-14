import CryptoKit
import Darwin
import Foundation

/// User-driven reads only. Descriptor-relative traversal refuses every symlink, including swaps
/// between validation and opening. Internal symlinks are deliberately refused as well.
public struct PresentationReader: PresentationDocumentReading {
    public init() {}

    public func read(_ request: PresentationReadRequest) async throws -> PresentationDocument {
        try await Task.detached(priority: .userInitiated) { try Self.snapshot(request) }.value
    }

    private static func snapshot(_ request: PresentationReadRequest) throws -> PresentationDocument {
        let (root, components) = try scopedPath(request)
        let descriptor = try openFile(root: root, components: components)
        defer { close(descriptor) }
        let before = try metadata(descriptor)
        guard before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1 else {
            throw PresentationReadError.notRegularFile
        }
        let data = try boundedData(descriptor)
        let after = try metadata(descriptor)
        guard stamp(before) == stamp(after) else { throw PresentationReadError.changedDuringRead }
        let revision = stamp(after) + ":" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let truncated = after.st_size > PresentationDocument.maximumBytes
        let text = try decode(data, truncated: truncated)
        return try window(text, request: request, revision: revision, truncated: truncated)
    }

    private static func scopedPath(_ request: PresentationReadRequest) throws -> (URL, [String]) {
        guard request.root.isFileURL, request.root.path.hasPrefix("/"),
              let path = PresentationReadRequest.localPath(request.reference) else {
            throw PresentationReadError.outsideScope
        }
        guard PresentationReadRequest.isMarkdownReference(request.reference) else {
            throw PresentationReadError.notMarkdown
        }
        try checkComponents(URL(fileURLWithPath: path).pathComponents)
        // The inventory supplies canonical roots. Do not adopt a newly retargeted root symlink.
        let root = request.root.standardizedFileURL
        guard root.path != "/", root.path != FileManager.default.homeDirectoryForCurrentUser.path else {
            throw PresentationReadError.outsideScope
        }
        try checkComponents(root.pathComponents)
        let candidate = path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL
            : request.root.appendingPathComponent(path).standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else {
            throw PresentationReadError.outsideScope
        }
        let components = String(candidate.path.dropFirst(root.path.count + 1)).components(separatedBy: "/")
        try checkComponents(components)
        return (root, components)
    }

    private static func checkComponents(_ components: [String]) throws {
        let denied: Set = [
            ".git", ".ssh", ".aws", ".azure", ".kube", ".gnupg", ".claude", ".codex", ".bridge",
            ".config", ".netrc", ".npmrc", ".pypirc", "credentials", "secrets",
        ]
        for component in components {
            let name = component.precomposedStringWithCanonicalMapping.lowercased()
            guard !denied.contains(name), !name.hasPrefix(".env"),
                  !name.contains("credential"), !name.contains("secret"),
                  !name.hasSuffix(".key"), !name.hasSuffix(".pem") else {
                throw PresentationReadError.forbiddenPath
            }
        }
    }

    private static func openFile(root: URL, components: [String]) throws -> Int32 {
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw openError() }
        defer { close(directory) }
        let rootComponents = root.pathComponents.dropFirst()
        // Foundation rewrites /private/{tmp,var,etc} to macOS's immutable system aliases.
        // Traverse their physical /private paths; all project-controlled symlinks stay refused.
        let physicalPrefix = ["tmp", "var", "etc"].contains(rootComponents.first ?? "") ? ["private"] : []
        for component in physicalPrefix + rootComponents + components.dropLast() {
            let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw openError() }
            close(directory)
            directory = next
        }
        guard let filename = components.last else { throw PresentationReadError.outsideScope }
        let file = openat(directory, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw openError() }
        return file
    }

    private static func openError() -> PresentationReadError {
        switch errno {
        case ENOENT: .missing
        case ELOOP, ENOTDIR: .forbiddenPath
        default: .unreadable
        }
    }

    private static func metadata(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw PresentationReadError.unreadable }
        return info
    }

    private static func stamp(_ info: stat) -> String {
        "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):"
            + "\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }

    private static func boundedData(_ descriptor: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count < PresentationDocument.maximumBytes {
            let count = Darwin.read(
                descriptor,
                &buffer,
                min(buffer.count, PresentationDocument.maximumBytes - data.count),
            )
            if count == 0 {
                break
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                throw PresentationReadError.unreadable
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private static func decode(_ data: Data, truncated: Bool) throws -> String {
        // Only an incomplete UTF-8 scalar at the byte ceiling may be omitted.
        for omitted in 0 ... (truncated ? min(3, data.count) : 0) {
            if let text = String(data: data.dropLast(omitted), encoding: .utf8) {
                return text
            }
        }
        throw PresentationReadError.invalidUTF8
    }

    private static func window(
        _ text: String, request: PresentationReadRequest, revision: String, truncated: Bool,
    ) throws -> PresentationDocument {
        let conflict = request.expectedRevision.map { $0 != revision } ?? false
        let index = conflict ? 0 : request.windowIndex
        guard index >= 0, index == 0 || request.expectedRevision != nil,
              index <= text.count / PresentationDocument.windowCharacters else {
            throw PresentationReadError.invalidWindow
        }
        let offset = index * PresentationDocument.windowCharacters
        guard offset < text.count || index == 0 else { throw PresentationReadError.invalidWindow }
        let body = String(text.dropFirst(offset).prefix(PresentationDocument.windowCharacters))
        return PresentationDocument(
            markdown: body, revision: revision, windowIndex: index,
            hasNextWindow: offset + body.count < text.count,
            isTruncated: truncated, revisionConflict: conflict,
        )
    }
}
