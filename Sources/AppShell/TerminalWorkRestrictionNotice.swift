import CoreDomain
import DesignSystem
import SwiftUI

/// The account governor owns the restriction; this surface only makes it visible.
private struct TerminalWorkRestrictionNotice: ViewModifier {
    let accountID: AccountID
    let sessionID: SessionID

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            let reason = CockpitAccountWorkReserve.shared.blocked[accountID]
            let feedback = CockpitAccountWorkReserve.shared.inputFeedback[sessionID]
            if reason != nil || feedback != nil {
                VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
                    noticeHeader(isRestricted: reason != nil, hasFeedback: feedback != nil)
                    if let reason {
                        Text(verbatim: reason)
                        Text(String(
                            localized: "Entwurf bearbeiten bleibt möglich. Senden wartet auf das Kontingent.",
                            bundle: .main,
                        ))
                    }
                    if let feedback {
                        Text(verbatim: feedback)
                    }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(CockpitSpacing.small)
                .foregroundStyle(.primary)
                .background(.orange.opacity(0.12))
                .accessibilityElement(children: .contain)
            }
            content
        }
    }

    private func noticeHeader(isRestricted: Bool, hasFeedback: Bool) -> some View {
        HStack {
            Label(
                isRestricted
                    ? String(localized: "Neue Arbeitsaufträge gesperrt", bundle: .main)
                    : String(localized: "Einfügehinweis", bundle: .main),
                systemImage: "pause.circle",
            )
            .font(.caption.weight(.semibold))
            Spacer()
            if hasFeedback {
                Button {
                    CockpitAccountWorkReserve.shared.inputFeedback[sessionID] = nil
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Einfügehinweis schließen", bundle: .main))
            }
        }
    }
}

extension View {
    func terminalWorkRestrictionNotice(accountID: AccountID, sessionID: SessionID) -> some View {
        modifier(TerminalWorkRestrictionNotice(accountID: accountID, sessionID: sessionID))
    }
}
