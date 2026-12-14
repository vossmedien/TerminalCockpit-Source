import CoreDomain
import Foundation

extension MemoryPackScope {
    var title: String {
        switch self {
        case .disabled: String(localized: "Memory aus", bundle: .main)
        case .global: String(localized: "Globales Memory", bundle: .main)
        case .project: String(localized: "Projekt-Memory", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .disabled: "brain"
        case .global: "brain.head.profile"
        case .project: "folder.badge.gearshape"
        }
    }
}
