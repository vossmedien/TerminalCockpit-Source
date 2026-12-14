import Darwin
import Foundation

struct SpikeE2EFileIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
}

enum SpikeE2EFileSecurity {
    static func requireCanonical(_ url: URL) throws {
        let path = url.path
        guard url.isFileURL,
              canonicalPath(for: url) == path,
              hasNoSymbolicLinkComponent(url)
        else {
            throw SpikeE2EFailureCode.unsafeProfile
        }
    }

    static func requirePrivateDirectory(
        _ url: URL,
        fileManager: FileManager = .default,
    ) throws -> SpikeE2EFileIdentity {
        try requireCanonical(url)
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber
        else {
            throw SpikeE2EFailureCode.unsafeProfile
        }
        return .init(device: device.uint64Value, inode: inode.uint64Value)
    }

    static func pathEntryExists(_ url: URL) -> Bool {
        var status = stat()
        return url.path.withCString { lstat($0, &status) } == 0
    }

    private static func hasNoSymbolicLinkComponent(_ url: URL) -> Bool {
        var currentPath = ""
        for component in url.pathComponents {
            currentPath = component == "/"
                ? "/"
                : (currentPath as NSString).appendingPathComponent(component)
            var status = stat()
            let result = currentPath.withCString { lstat($0, &status) }
            if result == 0, status.st_mode & S_IFMT == S_IFLNK {
                return false
            }
            if result != 0, errno != ENOENT {
                return false
            }
        }
        return true
    }

    private static func canonicalPath(for url: URL) -> String? {
        var cursor = url
        var missingComponents: [String] = []
        while true {
            if let resolved = resolvedPath(cursor.path) {
                return missingComponents.reversed().reduce(resolved) {
                    ($0 as NSString).appendingPathComponent($1)
                }
            }
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path, !cursor.lastPathComponent.isEmpty else { return nil }
            missingComponents.append(cursor.lastPathComponent)
            cursor = parent
        }
    }

    private static func resolvedPath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let result = buffer.withUnsafeMutableBufferPointer { output in
            path.withCString { realpath($0, output.baseAddress) }
        }
        guard result != nil else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }
}
