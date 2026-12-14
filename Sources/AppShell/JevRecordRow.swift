import CoreDomain
import DesignSystem
import SwiftUI

/// Column widths shared by the history header and its rows; the project takes the rest.
enum JevColumn {
    static let time: CGFloat = 56
    static let site: CGFloat = 170
    static let verdict: CGFloat = 150
    static let comparison: CGFloat = 130
    static let mode: CGFloat = 76
}

struct JevHistoryHeader: View {
    var body: some View {
        HStack(spacing: 12) {
            Text("Zeit").frame(width: JevColumn.time, alignment: .leading)
            Text("Projekt").frame(maxWidth: .infinity, alignment: .leading)
            Text("Aktion").frame(width: JevColumn.site, alignment: .leading)
            Text("Urteil").frame(width: JevColumn.verdict, alignment: .leading)
            Text("Vergleich").frame(width: JevColumn.comparison, alignment: .leading)
            Text("Modus").frame(width: JevColumn.mode, alignment: .leading)
        }
        .font(.caption.weight(.medium)).foregroundStyle(CockpitSignal.secondary)
        .padding(.horizontal, 12).padding(.bottom, 6)
        .accessibilityHidden(true)
    }

    static func dayTitle(_ day: Date) -> String {
        Calendar.current.isDateInToday(day)
            ? String(localized: "Heute", bundle: .main)
            : day.formatted(.dateTime.weekday(.wide).day().month())
    }
}

/// One verdict as a table row: time, project, action, verdict, comparison and mode.
struct JevRecordRow: View {
    let record: DecisionRecord

    var body: some View {
        let comparison = JevComparison(record)
        HStack(spacing: 12) {
            Text(record.at, format: .dateTime.hour().minute()).monospacedDigit()
                .foregroundStyle(CockpitSignal.secondary)
                .frame(width: JevColumn.time, alignment: .leading)
            HStack(spacing: 8) {
                Circle().fill(JevComparisonBadge.color(comparison)).frame(width: 8, height: 8)
                Text(record.project).fontWeight(.medium).foregroundStyle(CockpitSignal.paper).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(CockpitJev.siteTitle(record.site)).lineLimit(1).frame(width: JevColumn.site, alignment: .leading)
            Text(CockpitJev.verdictTitle(record.verdict)).lineLimit(1)
                .frame(width: JevColumn.verdict, alignment: .leading)
            HStack(spacing: 6) {
                JevComparisonBadge(comparison: comparison)
                Text(JevComparisonBadge.title(comparison)).foregroundStyle(JevComparisonBadge.color(comparison))
            }
            .frame(width: JevColumn.comparison, alignment: .leading)
            JevModeTag(mode: record.mode).frame(width: JevColumn.mode, alignment: .leading)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct JevComparisonBadge: View {
    let comparison: JevComparison

    var body: some View {
        Image(systemName: symbol).foregroundStyle(Self.color(comparison)).frame(width: 16)
            .help(Self.title(comparison)).accessibilityLabel(Self.title(comparison))
    }

    static func title(_ comparison: JevComparison) -> String {
        switch comparison {
        case .agrees: String(localized: "stimmt", bundle: .main)
        case .differs: String(localized: "abweichend", bundle: .main)
        case .pending: String(localized: "ungeprüft", bundle: .main)
        }
    }

    /// Signal role of a comparison: agreeing is done (filled), a difference asks for a look, an
    /// unchecked verdict stays a plain ring.
    static func role(_ comparison: JevComparison) -> CockpitSignal.Role {
        switch comparison {
        case .agrees: .done
        case .differs: .review
        case .pending: .muted
        }
    }

    static func color(_ comparison: JevComparison) -> Color {
        role(comparison).text
    }

    private var symbol: String {
        switch comparison {
        case .agrees: "checkmark.circle.fill"
        case .differs: "exclamationmark.circle.fill"
        case .pending: "circle.dotted"
        }
    }
}

struct JevModeTag: View {
    let mode: DecisionMode

    var body: some View {
        Text(Self.title(mode))
            .font(.caption.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(mode == .live ? CockpitSignal.info : CockpitSignal.secondary)
            .background(CockpitSignal.surfaceRaised, in: Capsule())
    }

    static func title(_ mode: DecisionMode) -> String {
        mode == .live ? String(localized: "Steuern", bundle: .main) : String(localized: "Schatten", bundle: .main)
    }
}
