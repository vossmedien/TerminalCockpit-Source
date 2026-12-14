import AccountFeature
import CodexAPI
import DesignSystem
import Foundation
import ReleaseChannelFeature
import SwiftUI

struct AccountSettingsSummary: Equatable {
    let title: String
    let message: String
    let systemImage: String
    let color: Color

    static func resolve(_ accounts: [ManagedAccountProfile]) -> Self {
        guard !accounts.isEmpty else {
            return emptySummary
        }
        if let attentionSummary = attentionSummary(accounts) {
            return attentionSummary
        }
        return connectedSummary(count: accounts.count)
    }
}

enum AccountManagementPresentationPolicy {
    static func allowsPresentation(isPrimaryWindow: Bool) -> Bool {
        isPrimaryWindow
    }

    static func resolvedPresentation(requested: Bool, isPrimaryWindow: Bool) -> Bool {
        requested && allowsPresentation(isPrimaryWindow: isPrimaryWindow)
    }
}

private extension AccountSettingsSummary {
    static var emptySummary: Self {
        Self(
            title: String(localized: "Noch kein Account eingerichtet", bundle: .main),
            message: String(
                localized: "Lege ein isoliertes Accountprofil an und starte danach die Anmeldung.",
                bundle: .main,
            ),
            systemImage: "person.crop.circle.badge.plus",
            color: .secondary,
        )
    }

    static func attentionSummary(_ accounts: [ManagedAccountProfile]) -> Self? {
        let reauthenticationCount = accounts.count {
            if case .reauthenticationRequired = $0.status {
                return true
            }
            return false
        }
        if reauthenticationCount > 0 {
            return reauthenticationSummary(count: reauthenticationCount)
        }
        let unavailableCount = accounts.count {
            if case .unavailable = $0.status {
                return true
            }
            return false
        }
        if unavailableCount > 0 {
            return unavailableSummary(count: unavailableCount)
        }
        return nil
    }

    static func reauthenticationSummary(count: Int) -> Self {
        Self(
            title: count == 1
                ? String(localized: "1 Account benötigt Anmeldung", bundle: .main)
                : String(localized: "\(count) Accounts benötigen Anmeldung", bundle: .main),
            message: String(
                localized: """
                Öffne die Accountverwaltung, aktualisiere den Status \
                und melde betroffene Profile erneut an.
                """,
                bundle: .main,
            ),
            systemImage: "person.crop.circle.badge.exclamationmark",
            color: CockpitSignal.workingText,
        )
    }

    static func unavailableSummary(count: Int) -> Self {
        Self(
            title: count == 1
                ? String(localized: "1 Account nicht erreichbar", bundle: .main)
                : String(localized: "\(count) Accounts nicht erreichbar", bundle: .main),
            message: String(
                localized: "Prüfe die Runtime-Verbindung und aktualisiere den Accountstatus.",
                bundle: .main,
            ),
            systemImage: "exclamationmark.triangle.fill",
            color: CockpitSignal.workingText,
        )
    }

    static func connectedSummary(count: Int) -> Self {
        Self(
            title: count == 1
                ? String(localized: "1 Account verbunden", bundle: .main)
                : String(localized: "\(count) Accounts verbunden", bundle: .main),
            message: String(
                localized: "Alle eingerichteten Profile melden aktuell einen gültigen Anmeldestatus.",
                bundle: .main,
            ),
            systemImage: "checkmark.circle.fill",
            color: CockpitSignal.doneText,
        )
    }
}
