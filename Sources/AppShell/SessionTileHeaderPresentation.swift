import Foundation
import SwiftUI

enum SessionTileHeaderMode: Equatable {
    case full
    case compact
    case narrow
}

enum SessionTileHeaderPresentation {
    static let rowSpacing: CGFloat = 8
    static let verticalInset: CGFloat = 12
    static let wideMinimumWidth: CGFloat = 520
    static let wideHeight: CGFloat = 104
    static let fullMinimumWidth: CGFloat = 680
    static let compactMinimumWidth: CGFloat = 336

    static func mode(for width: CGFloat) -> SessionTileHeaderMode {
        guard width.isFinite else { return .narrow }
        if width >= fullMinimumWidth {
            return .full
        }
        if width >= compactMinimumWidth {
            return .compact
        }
        return .narrow
    }
}

/// One native label style for adaptive action rows; labels remain available to accessibility.
struct HeaderControlLabelStyle: LabelStyle {
    let showsTitle: Bool
    static let expanded = Self(showsTitle: true)
    static let compact = Self(showsTitle: false)

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if showsTitle {
            Label(configuration).labelStyle(.titleAndIcon)
        } else {
            Label(configuration).labelStyle(.iconOnly)
        }
    }
}
