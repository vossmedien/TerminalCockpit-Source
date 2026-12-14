import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Filters the project list by name or path.
struct SidebarFilterField: View {
    @Binding var query: String

    var body: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            Image(systemName: "line.3.horizontal.decrease").foregroundStyle(CockpitSignal.secondary)
            TextField(String(localized: "Projekte filtern", bundle: .main), text: $query)
                .textFieldStyle(.plain)
                .foregroundStyle(CockpitSignal.paper)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(CockpitSignal.secondary)
                }
                .buttonStyle(CockpitSignalPressButtonStyle())
                .accessibilityLabel(String(localized: "Filter leeren", bundle: .main))
            }
        }
        .font(.callout)
        .padding(.horizontal, CockpitSpacing.small)
        .padding(.vertical, 6)
        .background(
            CockpitSignal.surfaceRaised,
            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
        )
        .overlay { CockpitSignalOutline(radius: CockpitSignal.rowRadius) }
        .onExitCommand { query = "" }
    }
}

/// A small section title such as "Aktiv" or "Favoriten".
struct SidebarSectionTitle: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .lineLimit(1)
            .font(.cockpitSignal(.caption2, .heavy))
            .foregroundStyle(CockpitSignal.secondary)
            .padding(.horizontal, CockpitSpacing.small)
            .padding(.top, CockpitSpacing.small)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The number of filter matches in the narrow sidebar: a magnifier with the count.
struct SidebarMatchCount: View {
    let count: Int
    let label: String

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "magnifyingglass")
            Text(verbatim: "\(count)").monospacedDigit()
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(CockpitSignal.secondary)
        .frame(maxWidth: .infinity)
        .padding(.top, CockpitSpacing.small)
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A folder group that opens and closes, with the number of projects in it; the whole row reacts.
struct SidebarGroupHeader: View {
    let title: String
    let count: Int
    let isExpanded: Bool
    /// The count means "your turn" (projects waiting for the user) and turns coral; such a section only
    /// shows while it has projects.
    var isYourTurn = false
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: CockpitSpacing.small) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CockpitSignal.secondary)
                    .frame(width: 14)
                Text(title).font(.callout.weight(.medium)).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                Spacer(minLength: 0)
                CockpitSignalCount(count, isYourTurn: isYourTurn)
            }
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .padding(.horizontal, CockpitSpacing.small)
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .help(isExpanded ? String(localized: "Gruppe einklappen", bundle: .main)
            : String(localized: "Gruppe aufklappen", bundle: .main))
        .accessibilityLabel(String(localized: "\(title), \(count) Projekte", bundle: .main))
        .accessibilityValue(isExpanded ? String(localized: "aufgeklappt", bundle: .main)
            : String(localized: "eingeklappt", bundle: .main))
    }
}

/// A 1-pt Signal hairline for separating sidebar or card groups without system grey dividers.
struct CockpitSignalHairline: View {
    var body: some View {
        Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
    }
}
