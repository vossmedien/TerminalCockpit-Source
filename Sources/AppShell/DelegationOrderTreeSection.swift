import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// The order tree in the existing order detail (SPAR-AC-10): order → parts → state → measured cost.
/// It states a saving only with a measured baseline; otherwise the line names the reason.
struct DelegationOrderTreeSection: View {
    let tree: DelegationOrderTree

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            header
            partList
            Divider()
            summary
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("spending.tree")
    }

    private var header: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            Image(systemName: tree.mode == .saving ? "leaf" : "circle.dashed")
                .foregroundStyle(tree.mode == .saving ? Color.accentColor : Color.secondary)
            Text(tree.headerLine)
                .font(.subheadline.weight(tree.mode == .saving ? .semibold : .regular))
            Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("spending.tree.header")
    }

    private var partList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(tree.parts) { part in
                row(part)
                if part.id != tree.parts.last?.id {
                    Divider().opacity(0.4)
                }
            }
        }
        .accessibilityIdentifier("spending.tree.parts")
    }

    private func row(_ part: DelegationOrderPart) -> some View {
        HStack(spacing: CockpitSpacing.small) {
            Image(systemName: Self.symbol(part))
                .foregroundStyle(Self.tint(part))
                .frame(width: 14)
            Text(part.id).monospaced()
            if let taskClass = part.taskClass {
                Text(taskClass).foregroundStyle(.secondary)
            }
            Text(DelegationOrderTree.stateText(part))
                .foregroundStyle(Self.tint(part))
                .lineLimit(2)
            Spacer(minLength: CockpitSpacing.small)
            if let wallSeconds = part.wallSeconds {
                Text("\(max(1, (wallSeconds + 30) / 60)) min").foregroundStyle(.secondary)
            }
            Text(Self.costText(part)).monospacedDigit()
            if let review = part.reviewCostUSD {
                Text("Review " + AcceptanceBudget.money(review)).monospacedDigit().foregroundStyle(.secondary)
            } else if part.decision != nil {
                Text(String(localized: "Review nicht gemessen", bundle: .main))
                    .foregroundStyle(.secondary)
            }
            if part.merged {
                Text(String(localized: "integriert", bundle: .main)).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("spending.tree.part." + part.id)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: CockpitSpacing.xSmall) {
                Text(String(localized: "Summe:", bundle: .main))
                Text(tree.cost.costUSD.map(AcceptanceBudget.money) ?? String(
                    localized: "nicht gemessen",
                    bundle: .main,
                ))
                .monospacedDigit()
                if tree.cost.unmeasuredParts > 0 {
                    Text(String(localized: "\(tree.cost.unmeasuredParts) Teil(e) nicht gemessen", bundle: .main))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            Text("gespart: " + tree.cost.savingsText)
                .font(.caption)
                .foregroundStyle(tree.cost.savings
                    .amountUSD == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("spending.tree.summary")
    }

    static func costText(_ part: DelegationOrderPart) -> String {
        if let usd = part.costUSD {
            return AcceptanceBudget.money(usd)
        }
        if part.neverRan {
            return String(localized: "kein Lauf", bundle: .main)
        }
        return part.costIsMeasured
            ? String(localized: "Kosten nicht in USD", bundle: .main)
            : String(localized: "nicht gemessen", bundle: .main)
    }

    static func symbol(_ part: DelegationOrderPart) -> String {
        if part.state == "declined" {
            return "exclamationmark.triangle"
        }
        if part.isAccepted {
            return part.merged ? "checkmark.seal" : "checkmark.circle"
        }
        if part.decision == "changesRequested" {
            return "arrow.uturn.backward.circle"
        }
        if !part.dependsOn.isEmpty, part.isOpen {
            return "clock"
        }
        switch part.state {
        case "started": return "circle.dotted"
        case "approved", "received": return "hourglass"
        case "ended": return "stop.circle"
        case "failed_start": return "exclamationmark.circle"
        case nil: return "questionmark.circle"
        default: return "circle"
        }
    }

    static func tint(_ part: DelegationOrderPart) -> Color {
        if part.state == "declined" {
            return .orange
        }
        if part.isAccepted {
            return .green
        }
        if part.decision == "changesRequested" {
            return .orange
        }
        return .secondary
    }
}

/// Loads the order trees of a task's work packages off the main thread; one reader, no second store.
struct OrchestrationOrderTrees: View {
    let task: OrchestrationTask
    let packages: [OrchestrationWorkPackage]
    @State private var trees: [DelegationOrderTree] = []

    private var packageIDs: [String] {
        packages.filter { $0.parentTaskID == task.id }.map(\.id.rawValue.uuidString)
    }

    var body: some View {
        ForEach(trees, id: \.orderID) { tree in
            DelegationOrderTreeSection(tree: tree)
        }
        .task(id: packageIDs) {
            let wanted = Set(packageIDs)
            trees = await Task.detached(priority: .utility) {
                let receipts = DelegationInbox.standard.recentReceipts(limit: 500)
                var seen: Set<String> = []
                return receipts.compactMap { receipt -> DelegationOrderTree? in
                    guard let package = receipt.workPackageID?.rawValue.uuidString, wanted.contains(package) else {
                        return nil
                    }
                    let key = receipt.planID ?? receipt.id
                    guard !seen.contains(key) else { return nil }
                    let tree = DelegationOrderTree(order: receipt, receipts: receipts)
                    guard tree.parts.count > 1 else { return nil }
                    seen.insert(key)
                    return tree
                }
            }.value
        }
    }
}
