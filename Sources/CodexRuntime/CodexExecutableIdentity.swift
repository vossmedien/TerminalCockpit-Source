import Foundation

public struct CodexExecutableIdentity: Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let size: UInt64
    public let modificationTime: TimeInterval

    public static func capture(_ url: URL, fileManager: FileManager = .default) throws -> Self {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber,
              let modificationDate = attributes[.modificationDate] as? Date
        else {
            throw CodexExecutableIdentityError.unavailable
        }
        return Self(
            device: device.uint64Value,
            inode: inode.uint64Value,
            size: size.uint64Value,
            modificationTime: modificationDate.timeIntervalSinceReferenceDate,
        )
    }

    public func validate(_ url: URL, fileManager: FileManager = .default) throws {
        guard try Self.capture(url, fileManager: fileManager) == self else {
            throw CodexExecutableIdentityError.changed
        }
    }
}

public enum CodexExecutableIdentityError: Error, Equatable, LocalizedError, Sendable {
    case changed
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .changed: String(localized: "Die geprüfte Codex-Datei wurde ausgetauscht.", bundle: .main)
        case .unavailable: String(localized: "Die Identität der Codex-Datei ist nicht prüfbar.", bundle: .main)
        }
    }
}
