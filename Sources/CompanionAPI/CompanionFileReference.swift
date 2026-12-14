import CryptoKit
import Foundation

/// Read-only history identity; independent of a running frontend or native Goal lease.
public struct CompanionFileSource: Codable, Equatable, Hashable, Sendable {
    public let projectID: UUID
    public let projectPath: String
    public let sessionPath: String
    public let sessionID: UUID
    public let accountID: UUID
    public let historyAccountID: UUID
    public let threadID: String

    public init(
        projectID: UUID, projectPath: String, sessionPath: String, sessionID: UUID,
        accountID: UUID, historyAccountID: UUID, threadID: String,
    ) {
        self.projectID = projectID
        self.projectPath = projectPath
        self.sessionPath = sessionPath
        self.sessionID = sessionID
        self.accountID = accountID
        self.historyAccountID = historyAccountID
        self.threadID = threadID
    }

    public var isValid: Bool {
        [projectPath, sessionPath].allSatisfy {
            $0.hasPrefix("/") && CompanionSessionBinding.validText($0, maximum: 4096)
        } && CompanionSessionBinding.validText(threadID, maximum: 512)
    }
}

/// Published by the Mac for one link in one retained message. A client cannot grant itself a path.
public struct CompanionFileReference: Codable, Equatable, Identifiable, Sendable {
    public static let lifetime: TimeInterval = 15 * 60
    public let id: UUID
    public let source: CompanionFileSource
    public let messageID: String
    public let link: String
    public let expiresAt: Date

    public static func messageKey(_ stableKey: String) -> String {
        var hex = ""
        hex.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(stableKey.utf8)) {
            hex.append(hexDigits[Int(byte >> 4)])
            hex.append(hexDigits[Int(byte & 0x0F)])
        }
        return hex
    }

    /// Lowercase, as `%02x` wrote it; formatting each byte cost more than the hash (1898 sample).
    private static let hexDigits = Array("0123456789abcdef")

    public init(id: UUID = UUID(), source: CompanionFileSource, messageID: String, link: String, expiresAt: Date) {
        self.id = id
        self.source = source
        self.messageID = messageID
        self.link = link
        self.expiresAt = expiresAt
    }

    public func isCurrent(now: Date = Date()) -> Bool {
        isWellFormed && isWithinLifetime(now: now)
    }

    /// The time-independent half of `isCurrent`; it never changes for one reference, so a holder of
    /// many references checks it once instead of on every pass.
    public var isWellFormed: Bool {
        source.isValid && CompanionSessionBinding.validText(messageID, maximum: 8192)
            && CompanionSessionBinding.validText(link, maximum: 8192)
    }

    /// The time-dependent half of `isCurrent`.
    public func isWithinLifetime(now: Date = Date()) -> Bool {
        expiresAt.timeIntervalSince1970.isFinite && now < expiresAt
            && expiresAt <= now.addingTimeInterval(Self.lifetime + 60)
    }
}

/// Bytes travel only in the existing authenticated result envelope, never in a session snapshot.
public struct CompanionFileReply: Codable, Equatable, Sendable {
    public static let maximumBytes = 600_000
    public let requestID: UUID
    public let reference: CompanionFileReference
    public let pairID: UUID
    public let epoch: UInt64
    public let recipientID: UUID
    public let name: String
    public let data: Data
    public let expiresAt: Date

    public init(
        requestID: UUID, reference: CompanionFileReference, pairID: UUID, epoch: UInt64,
        recipientID: UUID, name: String, data: Data, expiresAt: Date,
    ) {
        self.requestID = requestID
        self.reference = reference
        self.pairID = pairID
        self.epoch = epoch
        self.recipientID = recipientID
        self.name = name
        self.data = data
        self.expiresAt = expiresAt
    }

    public func isValid(now: Date = Date()) -> Bool {
        reference.isCurrent(now: now) && epoch > 0 && data.count <= Self.maximumBytes
            && CompanionSessionBinding.validText(name, maximum: 255)
            && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
            && CompanionFileLink.allowedExtensions.contains(URL(fileURLWithPath: name).pathExtension.lowercased())
            && expiresAt.timeIntervalSince1970.isFinite && now < expiresAt
            && expiresAt <= now.addingTimeInterval(120)
    }
}

public extension CompanionSessionSnapshot {
    func fileLinks(forMessageID messageID: String) -> [CompanionFileReference] {
        (fileLinks ?? []).filter {
            $0.messageID == messageID && $0.source.sessionID == sessionID
                && $0.source.accountID == sourceAccountID && $0.source.threadID == sourceThreadID
        }
    }
}
