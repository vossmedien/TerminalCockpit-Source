import CoreDomain
import CoreGraphics
import DesignSystem
import Foundation
import PersistenceAPI

/// The size a user gave a grid tile. Width is a share of the grid row, so it scales with the window;
/// height is in points. Either stays automatic until the user drags it.
struct SessionTileLayoutPreference: Equatable, Sendable {
    /// Sizes saved before tiles took the dragged size: flex weights per row and 64 pt height levels.
    struct Legacy: Equatable, Sendable {
        static let standard = Legacy(widthWeight: 2, heightLevel: 2)

        var widthWeight: Int
        var heightLevel: Int
    }

    static let standard = SessionTileLayoutPreference()

    /// Share of the grid row, its spacing included: `share × (row width + spacing) − spacing`.
    var widthShare: CGFloat?
    /// Height in points, never below the grid's minimum.
    var height: CGFloat?
    /// Set when the user sized the tile while it was alone in its row: no later tile moves up next to
    /// it, and while it is alone it keeps its own width. A tile left alone by closing or reordering
    /// others fills its row instead.
    var endsRow = false
    /// The weight builds before format 2 read, chosen so that they show the same rows; it never
    /// changes the layout here. Nil stands for the weight closest to the share of a full row.
    private(set) var compatibleWeight: Int?
    /// A size saved in the legacy format; the grid converts it with its real width.
    var legacy: Legacy?

    init(widthShare: CGFloat? = nil, height: CGFloat? = nil, endsRow: Bool = false) {
        self.widthShare = widthShare.flatMap { $0.isFinite && $0 > 0 ? min($0, 1) : nil }
        self.height = height.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.endsRow = endsRow
    }

    init(legacy: Legacy) {
        self.legacy = Legacy(
            widthWeight: max(legacy.widthWeight, 1),
            heightLevel: max(legacy.heightLevel, 1),
        )
    }

    init(_ persisted: PersistedSessionTileLayout) {
        if persisted.isLegacy {
            self.init(legacy: Legacy(widthWeight: persisted.widthWeight, heightLevel: persisted.heightLevel))
        } else {
            self.init(
                widthShare: persisted.widthShare.map { CGFloat($0) },
                height: persisted.height.map { CGFloat($0) },
                endsRow: persisted.endsRow,
            )
            setCompatibleWeight(persisted.widthWeight)
        }
    }

    /// Untouched by the user: the grid sizes it. The weight kept for older builds does not count.
    var isAutomatic: Bool {
        widthShare == nil && height == nil && !endsRow && legacy == nil
    }

    mutating func setCompatibleWeight(_ weight: Int) {
        let weight = max(weight, 1)
        compatibleWeight = weight == closestWeight ? nil : weight
    }

    /// The share of a full row of four standard tiles, or the standard weight.
    private var closestWeight: Int {
        let budget = CGFloat(WorkspaceGridLayout.maximumItemsPerRow * Legacy.standard.widthWeight)
        return widthShare.map { max(1, Int(($0 * budget).rounded())) } ?? Legacy.standard.widthWeight
    }

    /// Keeps a legacy size untouched; for newer sizes it also writes the weight and level older
    /// builds read.
    func persisted(_ sessionID: SessionID) -> PersistedSessionTileLayout {
        if let legacy {
            return PersistedSessionTileLayout(
                sessionID: sessionID,
                widthWeight: legacy.widthWeight,
                heightLevel: legacy.heightLevel,
            )
        }
        return PersistedSessionTileLayout(
            sessionID: sessionID,
            widthShare: widthShare.map(Double.init),
            height: height.map(Double.init),
            endsRow: endsRow,
            widthWeight: compatibleWeight ?? closestWeight,
            heightLevel: compatibleLevel(minimumHeight: SessionTileLayout.minimumHeight),
        )
    }

    /// The 64 pt height level builds before format 2 read.
    func compatibleLevel(minimumHeight: CGFloat) -> Int {
        height.map { max(1, 1 + Int((($0 - minimumHeight) / SessionTileLayout.heightStep).rounded())) }
            ?? Legacy.standard.heightLevel
    }
}

enum SessionTileLayout {
    static let headerHeight: CGFloat = 176
    static let minimumWidth = CockpitLayout.minimumTileWidth
    /// Terminal lines every tile shows at least; the grid scrolls rather than squeezing tiles.
    static let minimumLinesKey = "cockpit.grid.minimum-terminal-lines"
    static let defaultMinimumLines = 24
    static let fewestMinimumLines = 8
    /// Terminal padding and the status line below the rows.
    static let terminalChrome: CGFloat = 20
    /// Automatic tiles are this much taller than the minimum; also one keyboard height step.
    static let heightStep: CGFloat = 64
    /// One keyboard width step: a customer-beenth of the grid row.
    static let widthStepShare: CGFloat = 1.0 / 16

    /// The header plus `lines` terminal lines at `fontSize`.
    static func minimumHeight(fontSize: CGFloat, lines: Int) -> CGFloat {
        (headerHeight + terminalChrome + CGFloat(max(lines, fewestMinimumLines)) * lineHeight(fontSize)).rounded(.up)
    }

    /// One terminal row at a font size, as monospaced system fonts lay it out.
    static func lineHeight(_ fontSize: CGFloat) -> CGFloat {
        (fontSize * 1.22).rounded(.up)
    }

    /// The current minimum, from the terminal font size and the chosen number of lines.
    static var minimumHeight: CGFloat {
        let defaults = UserDefaults.cockpit
        let size = defaults.object(forKey: "cockpit.terminal.font-size") as? Double
            ?? Double(CockpitTypography.defaultTerminalFontSize)
        let lines = defaults.object(forKey: minimumLinesKey) as? Int ?? defaultMinimumLines
        return minimumHeight(fontSize: CockpitTypography.clampedTerminalFontSize(size), lines: lines)
    }
}

enum WorkspaceGridLayout {
    static let toolbarClearance: CGFloat = 32
    static let maximumItemsPerRow = 4
}
