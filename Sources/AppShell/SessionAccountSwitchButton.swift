import DesignSystem
import Foundation
import SwiftUI

struct SessionAccountSwitchButton: View {
    let accountName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: CockpitSpacing.xSmall) {
                Text(accountName)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(CockpitInlineButtonStyle())
        .foregroundStyle(.secondary)
        .help(String(localized: "Account dieser Session wechseln", bundle: .main))
        .accessibilityLabel("Account \(accountName)")
        .accessibilityHint(
            String(localized: "Öffnet den sicheren Wechsel zu einem anderen isolierten Accountprofil.", bundle: .main),
        )
    }
}
