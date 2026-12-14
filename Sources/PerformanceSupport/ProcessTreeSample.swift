import Foundation

public struct ProcessTreeSample: Codable, Sendable {
    public let capturedAt: Date
    public let processCount: Int
    public let appRSSKilobytes: Int
    public let childRSSKilobytes: Int
    public let appCPUPercent: Double
    public let childCPUPercent: Double

    public var totalRSSKilobytes: Int {
        appRSSKilobytes + childRSSKilobytes
    }

    public var totalCPUPercent: Double {
        appCPUPercent + childCPUPercent
    }

    public init(
        capturedAt: Date = Date(),
        processCount: Int = 1,
        appRSSKilobytes: Int,
        childRSSKilobytes: Int,
        appCPUPercent: Double,
        childCPUPercent: Double,
    ) {
        self.capturedAt = capturedAt
        self.processCount = processCount
        self.appRSSKilobytes = appRSSKilobytes
        self.childRSSKilobytes = childRSSKilobytes
        self.appCPUPercent = appCPUPercent
        self.childCPUPercent = childCPUPercent
    }
}

public enum ProcessSampleError: Error, Equatable, Sendable {
    case incompleteEvidence
    case missingRoot
    case parseLoss
    case psFailed
}
