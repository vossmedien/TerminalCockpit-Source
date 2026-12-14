import Darwin
import Foundation

/// Content-free metadata proving that a profile owns one private regular credentials file.
public struct CodexCredentialsFileMetadata: Equatable, Sendable {
    public let ownerID: uid_t
    public let linkCount: UInt64
    public let permissions: Int
    public let deviceID: UInt64
    public let fileID: UInt64

    init(attributes: [FileAttributeKey: Any], url: URL) throws {
        guard let owner = attributes[.ownerAccountID] as? NSNumber,
              let links = attributes[.referenceCount] as? NSNumber,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber,
              let file = attributes[.systemFileNumber] as? NSNumber
        else {
            throw CodexRuntimeProfileError.unsafeCredentialsFile(url)
        }
        ownerID = owner.uint32Value
        linkCount = links.uint64Value
        self.permissions = permissions.intValue
        deviceID = device.uint64Value
        fileID = file.uint64Value
    }
}
