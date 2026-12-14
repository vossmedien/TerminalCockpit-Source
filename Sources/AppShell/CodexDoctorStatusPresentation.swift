import CodexAPI
import DesignSystem
import Foundation
import ReleaseChannelFeature
import SwiftUI

extension CodexDoctorStatus {
    var doctorTitle: String {
        switch self {
        case .ok: String(localized: "In Ordnung", bundle: .main)
        case .warning: String(localized: "Mit Warnungen", bundle: .main)
        case .fail: String(localized: "Fehler gefunden", bundle: .main)
        case .unknown: String(localized: "Unbekannter Status", bundle: .main)
        }
    }

    var doctorSymbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .fail: "xmark.octagon.fill"
        case .unknown: "questionmark.circle.fill"
        }
    }

    var doctorColor: Color {
        switch self {
        case .ok: CockpitSignal.doneText
        case .warning: CockpitSignal.workingText
        case .fail: CockpitSignal.actionText
        case .unknown: CockpitSignal.secondary
        }
    }
}
