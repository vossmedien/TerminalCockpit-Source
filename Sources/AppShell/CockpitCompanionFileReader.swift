import CompanionAPI
import Darwin
import Foundation

/// Descriptor-relative read: no symlink is followed, including in the trusted working directory.
enum CockpitCompanionFileReader {
    static func read(_ reference: CompanionFileReference) throws -> (name: String, data: Data) {
        guard reference.isCurrent() else { throw CompanionFileFailure.unavailable }
        guard let path = CompanionFileLink.path(of: reference.link) else { throw CompanionFileFailure.denied }
        let root = reference.source.sessionPath
        let relative: String
        if path.hasPrefix("/") {
            guard path.hasPrefix(root + "/") else { throw CompanionFileFailure.denied }
            relative = String(path.dropFirst(root.count + 1))
        } else {
            relative = path
        }
        let parts = relative.split(separator: "/").map(String.init)
        guard let name = parts.last, parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.hasPrefix(".") }),
              name.utf8.count <= 255 else { throw CompanionFileFailure.denied }
        guard CompanionFileLink.allowedExtensions.contains(URL(fileURLWithPath: name).pathExtension.lowercased())
        else { throw CompanionFileFailure.unsupported }
        let directory = try openDirectory(root)
        defer { close(directory) }
        let parent = try descend(parts.dropLast(), from: directory)
        defer { close(parent) }
        let file = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw failure() }
        defer { close(file) }
        return try (name, contents(of: file))
    }

    private static func openDirectory(_ path: String) throws -> Int32 {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
            throw CompanionFileFailure.denied
        }
        let root = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { throw failure() }
        defer { close(root) }
        return try descend(path.split(separator: "/").map(String.init)[...], from: root)
    }

    private static func descend(_ parts: ArraySlice<String>, from root: Int32) throws -> Int32 {
        var directory = dup(root)
        guard directory >= 0 else { throw failure() }
        do {
            for part in parts {
                guard part != ".", part != ".." else { throw CompanionFileFailure.denied }
                let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw failure() }
                close(directory)
                directory = next
            }
            return directory
        } catch {
            close(directory)
            throw error
        }
    }

    private static func contents(of file: Int32) throws -> Data {
        var before = stat()
        guard fstat(file, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_nlink == 1 else {
            throw CompanionFileFailure.denied
        }
        guard before.st_size >= 0, before.st_size <= CompanionFileReply.maximumBytes else {
            throw CompanionFileFailure.oversized
        }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(file, &buffer, buffer.count)
            if count < 0, errno == EINTR {
                continue
            }
            guard count >= 0 else { throw CompanionFileFailure.unavailable }
            if count == 0 {
                break
            }
            guard result.count + count <= CompanionFileReply.maximumBytes else { throw CompanionFileFailure.oversized }
            result.append(contentsOf: buffer.prefix(count))
        }
        var after = stat()
        guard fstat(file, &after) == 0, before.st_size == after.st_size, Int64(result.count) == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw CompanionFileFailure.changed }
        return result
    }

    private static func failure() -> CompanionFileFailure {
        errno == ENOENT || errno == ENOTDIR ? .unavailable : .denied
    }
}
