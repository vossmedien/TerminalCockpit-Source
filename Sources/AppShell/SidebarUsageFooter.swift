import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI
import UsageFeature

/// Remaining quota per account at the bottom of the sidebar; its account list can be minimized,
/// while the details remain reachable from the header.
struct SidebarUsageFooter: View {
    let isCompact: Bool
    private let bridge = CockpitUsageBridge.shared
    @State private var showsDetails = false
    /// Only a refresh the user asked for turns the symbol: the automatic read every five minutes takes
    /// 10–30 s with many Claude accounts, and a turning symbol makes SwiftUI render the whole window
    /// every frame for that long (Labor 9005: Hauptthread im Dauer-Displayzyklus).
    @State private var isRefreshingByUser = false
    @AppStorage("cockpit.sidebar.usage-collapsed") private var isCollapsed = false

    var body: some View {
        let all = Self.lines(bridge.allRows, now: presentationDate)
        let quotas = all.filter { !$0.isCredit }
        let credits = all.filter(\.isCredit)
        if !all.isEmpty {
            VStack(alignment: .trailing, spacing: 4) {
                header
                if isCompact {
                    SidebarUsageCircles(lines: all, isCompact: isCompact)
                } else if isCollapsed {
                    // Minimized still shows every account's number, quota and credit alike.
                    SidebarUsageGrid(lines: quotas + credits)
                        .padding(8)
                        .background(
                            CockpitSignal.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous),
                        )
                        .overlay { CockpitSignalOutline(radius: 12) }
                } else if all.count > Self.unscrolledLineLimit {
                    // Many accounts would push the project list out of the sidebar; the block keeps
                    // a fixed height and scrolls instead.
                    ScrollView { details(quotas: quotas, credits: credits).cockpitSignalScrollers() }
                        .frame(height: Self.scrolledHeight)
                        .background(
                            CockpitSignal.surfaceRaised,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous),
                        )
                        .overlay { CockpitSignalOutline(radius: 12) }
                } else {
                    details(quotas: quotas, credits: credits)
                        .background(
                            CockpitSignal.surfaceRaised,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous),
                        )
                        .overlay { CockpitSignalOutline(radius: 12) }
                }
            }
        }
    }
}

extension SidebarUsageFooter {
    /// An account takes two rows (value and windows, about 86 pt), so four or more scroll inside
    /// 220 pt; with six the block outgrew a 720-pt window (independent check of build 9007).
    static let unscrolledLineLimit = 3
    static let scrolledHeight: CGFloat = 220

    private func details(quotas: [SidebarUsageLine], credits: [SidebarUsageLine]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            group(String(localized: "Abo-Kontingente", bundle: .main), quotas)
            if !credits.isEmpty {
                if !quotas.isEmpty {
                    CockpitSignalHairline()
                }
                group(String(localized: "Guthaben", bundle: .main), credits)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The bridge's clock invalidates the view each minute; windows are assessed at real now.
    private var presentationDate: Date {
        _ = bridge.observedAt
        return Date()
    }

    static func lines(_ rows: [UsageAccountRow], now: Date) -> [SidebarUsageLine] {
        let names = UsageShortNames.make(rows.map(\.account.alias))
        return zip(rows, names).map { SidebarUsageLine(row: $0, now: now, shortName: $1) }
    }

    @ViewBuilder
    private var header: some View {
        if isCompact {
            detailsButton.frame(maxWidth: .infinity)
        } else {
            HStack(spacing: 6) {
                accordionButton
                detailsButton
                refreshButton
            }
            .foregroundStyle(CockpitSignal.secondary)
        }
    }

    private var accordionButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { isCollapsed.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                if !isCompact {
                    Text(String(localized: "Kontingente", bundle: .main))
                        .font(.caption.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity, minHeight: CockpitLayout.minimumInteractiveSize, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .foregroundStyle(CockpitSignal.secondary)
        .help(collapseTitle)
        .accessibilityLabel(collapseTitle)
        .accessibilityValue(isCollapsed ? "Minimiert" : "Ausgeklappt")
    }

    private var detailsButton: some View {
        Button { showsDetails.toggle() } label: {
            Image(systemName: "info.circle")
                .frame(width: CockpitLayout.minimumInteractiveSize, height: CockpitLayout.minimumInteractiveSize)
                .contentShape(.rect)
        }
        .buttonStyle(CockpitIconButtonStyle(isActive: showsDetails))
        .foregroundStyle(CockpitSignal.secondary)
        .help(String(localized: "Kontingentdetails öffnen", bundle: .main))
        .accessibilityLabel(String(localized: "Kontingentdetails öffnen", bundle: .main))
        .cockpitPopover(isPresented: $showsDetails, arrowEdge: .trailing) {
            if let controller = bridge.controller {
                UsageOverviewPopover(controller: controller)
            }
        }
    }

    private var collapseTitle: String {
        isCollapsed
            ? String(localized: "Kontingentanzeige ausklappen", bundle: .main)
            : String(localized: "Kontingentanzeige minimieren", bundle: .main)
    }

    var refreshButton: some View {
        Button {
            isRefreshingByUser = true
            Task {
                await bridge.refreshNow()
                isRefreshingByUser = false
            }
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.caption2.weight(.semibold))
                .symbolEffect(.rotate, isActive: isRefreshingByUser)
        }
        .buttonStyle(CockpitIconButtonStyle())
        .foregroundStyle(CockpitSignal.secondary)
        .disabled(bridge.isRefreshing)
        .help(String(localized: "Kontingente jetzt aktualisieren", bundle: .main))
        .accessibilityLabel(String(localized: "Kontingente jetzt aktualisieren", bundle: .main))
    }

    @ViewBuilder
    func group(_ title: String, _ lines: [SidebarUsageLine]) -> some View {
        if !lines.isEmpty {
            HStack {
                Text(title).font(.caption2.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                    .textCase(.uppercase)
                Spacer()
            }
            ForEach(lines) { line in
                SidebarUsageLineView(line: line)
            }
        }
    }
}
