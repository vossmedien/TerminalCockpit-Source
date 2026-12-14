import DesignSystem
import SwiftUI

extension WorkspaceOverview {
    var gridViewKey: String {
        destination.storageKey
    }

    var arrangedColumns: Int {
        SessionGridArrangement.columns(in: arrangedColumnsByView, view: gridViewKey)
    }

    func setArrangedColumns(_ columns: Int) {
        arrangedColumnsByView = SessionGridArrangement.storing(columns, in: arrangedColumnsByView, view: gridViewKey)
    }

    /// Small automatic grids recover their columns after a narrow window becomes wide again.
    func effectiveArrangedColumns(width: CGFloat) -> Int? {
        guard arrangedColumns > 0 else { return nil }
        let capacity = SessionTileGridGeometry(spacing: CockpitSpacing.medium).capacity(width: width)
        return min(gridSessions.count <= 3 ? gridSessions.count : arrangedColumns, capacity)
    }

    /// Row height that makes an arranged grid end exactly at the bottom of the window.
    func arrangedRowHeight(viewportSize: CGSize) -> CGFloat? {
        guard arrangedColumns > 0, !gridSessions.isEmpty, headerHeight > 0 else { return nil }
        let width = viewportSize.width - CockpitSpacing.large * 2
        let columns = effectiveArrangedColumns(width: width) ?? 1
        let rows = CGFloat(Int((Double(gridSessions.count) / Double(max(columns, 1))).rounded(.up)))
        let available = arrangedAvailableHeight(viewportSize: viewportSize)
        let height = (available - CockpitSpacing.medium * (rows - 1)) / rows
        return max(SessionTileLayout.minimumHeight, height.rounded(.down))
    }

    /// Use the same measured space for choosing columns and filling the arranged rows.
    private func arrangedAvailableHeight(viewportSize: CGSize) -> CGFloat {
        let chrome = headerHeight > 0
            ? WorkspaceGridLayout.toolbarClearance + headerHeight + CockpitSpacing.large + CockpitSpacing.xLarge
            : SessionGridArrangement.chromeHeight
        return viewportSize.height - chrome - minimizedGridInset
    }

    func arrangeTiles() {
        let width = viewportSize.width - CockpitSpacing.large * 2
        guard let result = SessionGridArrangement.arrange(
            count: gridSessions.count,
            available: CGSize(
                width: width,
                height: arrangedAvailableHeight(viewportSize: viewportSize),
            ),
            spacing: CockpitSpacing.medium,
            capacity: SessionTileGridGeometry(spacing: CockpitSpacing.medium).capacity(width: width),
            prefersSingleRowForThree: prefersSingleRowForThree,
        ) else { return }
        invalidateGridPreviews()
        withAnimation(.spring(duration: 0.4, bounce: 0.1)) {
            let order = SessionGridArrangement.grouped(
                gridSessions.map(\.id), projection: gridConnectionsNavigation.projection,
            )
            if order != gridSessions.map(\.id) {
                reorder(SessionTileMove.merging(order, into: tileOrder))
            }
            setArrangedColumns(result.columns)
            arrange?(gridSessions, result.preference)
        }
    }

    func arrangeNewSessionsIfReady() {
        guard arrange != nil, gridWidth > 0, viewportSize.width > 0,
              arrangedAvailableHeight(viewportSize: viewportSize) > 0, headerHeight > 0,
              creationArrangement.consume(in: gridViewKey, visible: Set(gridSessions.map(\.id))) else { return }
        arrangeTiles()
    }
}
