import CoreDomain
import DesignSystem
import SwiftUI

/// The tile being resized by one of its edges, with the sizes the grid gets on release. Only the
/// preview reads it, so following the pointer never renders the tiles again.
@MainActor
@Observable
final class SessionTileResizeModel {
    struct Active: Equatable {
        let source: SessionID
        let plan: SessionTileResizePlan
    }

    var active: Active?
}

private struct SessionTileResizePreviewLayer: View {
    let model: SessionTileResizeModel

    var body: some View {
        if let plan = model.active?.plan {
            SessionTileResizePreview(plan: plan)
        }
    }
}

extension WorkspaceOverview {
    /// The grid as it is laid out now; resizing, its preview and the layout all use it.
    var gridGeometry: SessionTileGridGeometry {
        SessionTileGridGeometry(
            spacing: CockpitSpacing.medium,
            columnLimit: effectiveArrangedColumns(width: gridWidth),
            fillRowHeight: arrangedRowHeight(viewportSize: viewportSize),
        )
    }

    var tilePreferences: [SessionTileLayoutPreference] {
        gridSessions.map { tileLayouts[$0.id.rawValue] ?? .standard }
    }

    /// Which edges of each tile can follow the pointer where the tile sits now.
    var tileResizeEdges: [SessionID: SessionTileResizeEdges] {
        guard gridWidth > 0 else { return [:] }
        let edges = SessionTileResizing.movableEdges(tilePreferences, width: gridWidth, geometry: gridGeometry)
        return Dictionary(zip(gridSessions.map(\.id), edges)) { first, _ in first }
    }

    var tileResizeHandler: SessionTileResizeHandler {
        SessionTileResizeHandler(
            changed: { id, direction, translation in
                tileResize.active = resizePlan(id, direction: direction, translation: translation)
                    .map { SessionTileResizeModel.Active(source: id, plan: $0) }
            },
            ended: { id, direction, translation in
                tileResize.active = nil
                resizePlan(id, direction: direction, translation: translation).map(apply)
            },
            cancelled: { id in
                if tileResize.active?.source == id {
                    tileResize.active = nil
                }
            },
            step: { id, step in
                stepPlan(id, step).map(apply)
            },
        )
    }

    var tileResizePreview: some View {
        SessionTileResizePreviewLayer(model: tileResize)
    }

    private func resizePlan(
        _ id: SessionID,
        direction: SessionTileResizeDirection,
        translation: CGSize,
    ) -> SessionTileResizePlan? {
        guard gridWidth > 0, let index = gridSessions.firstIndex(where: { $0.id == id }) else { return nil }
        return SessionTileResizing.plan(
            tilePreferences,
            index: index,
            growth: direction.adjustedTranslation(translation),
            side: direction.side,
            fromTop: direction.fromTop,
            width: gridWidth,
            geometry: gridGeometry,
        )
    }

    /// Arrow keys and VoiceOver change the width by a customer-beenth of the row and the height by 64 pt.
    private func stepPlan(_ id: SessionID, _ step: SessionTileResizeHandler.Step) -> SessionTileResizePlan? {
        guard gridWidth > 0, let index = gridSessions.firstIndex(where: { $0.id == id }) else { return nil }
        let geometry = gridGeometry
        let widthStep = ((gridWidth + geometry.spacing) * SessionTileLayout.widthStepShare).rounded()
        let growth = switch step {
        case .wider: CGSize(width: widthStep, height: 0)
        case .narrower: CGSize(width: -widthStep, height: 0)
        case .taller: CGSize(width: 0, height: SessionTileLayout.heightStep)
        case .shorter: CGSize(width: 0, height: -SessionTileLayout.heightStep)
        case .standard: CGSize.zero
        }
        guard step != .standard else {
            return SessionTileResizing.reset(tilePreferences, index: index, width: gridWidth, geometry: geometry)
        }
        return SessionTileResizing.plan(
            tilePreferences,
            index: index,
            growth: growth,
            side: .trailing,
            width: gridWidth,
            geometry: geometry,
        )
    }

    /// Applies exactly the previewed sizes; a hand-resized arranged grid stops being arranged.
    private func apply(_ plan: SessionTileResizePlan) {
        let changed = Dictionary(
            plan.changedIndices.map { (gridSessions[$0].id.rawValue, plan.preferences[$0]) },
            uniquingKeysWith: { first, _ in first },
        )
        if plan.endsArrangement {
            setArrangedColumns(0)
        }
        if !changed.isEmpty {
            resize(changed)
        }
    }
}
