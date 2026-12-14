import CoreDomain
import Foundation

/// A grid tile's size. Format 1 stored flex weights and 64 pt height levels only; format 2 stores the
/// width as a share of the grid row and the height in points, and keeps weights and levels that give
/// older builds the same rows. Format 1 records decode unchanged; the grid converts them once it
/// knows its width, because weights only mean a size together with the row they share.
public struct PersistedSessionTileLayout: Codable, Equatable, Sendable {
    public static let legacyFormat = 1
    public static let currentFormat = 2

    public let sessionID: SessionID
    public var widthWeight: Int
    public var heightLevel: Int
    /// Share of the grid row, spacing included; nil keeps the width automatic.
    public var widthShare: Double?
    /// Height in points; nil keeps the height automatic.
    public var height: Double?
    /// The user sized the tile while it was alone in its row: no later tile moves up next to it.
    public var endsRow: Bool
    public var format: Int

    /// A format 1 layout.
    public init(sessionID: SessionID, widthWeight: Int, heightLevel: Int) {
        self.sessionID = sessionID
        self.widthWeight = widthWeight
        self.heightLevel = heightLevel
        endsRow = false
        format = Self.legacyFormat
    }

    /// A format 2 layout with the weights and levels older builds read.
    public init(
        sessionID: SessionID,
        widthShare: Double?,
        height: Double?,
        endsRow: Bool = false,
        widthWeight: Int,
        heightLevel: Int,
    ) {
        self.sessionID = sessionID
        self.widthShare = widthShare
        self.height = height
        self.endsRow = endsRow
        self.widthWeight = widthWeight
        self.heightLevel = heightLevel
        format = Self.currentFormat
    }

    public var isLegacy: Bool {
        format < Self.currentFormat
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID
        case widthWeight
        case heightLevel
        case widthShare
        case height
        case endsRow
        case format
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try container.decode(SessionID.self, forKey: .sessionID)
        widthWeight = try container.decode(Int.self, forKey: .widthWeight)
        heightLevel = try container.decode(Int.self, forKey: .heightLevel)
        widthShare = try container.decodeIfPresent(Double.self, forKey: .widthShare)
        height = try container.decodeIfPresent(Double.self, forKey: .height)
        endsRow = try container.decodeIfPresent(Bool.self, forKey: .endsRow) ?? false
        format = try container.decodeIfPresent(Int.self, forKey: .format) ?? Self.legacyFormat
    }
}
