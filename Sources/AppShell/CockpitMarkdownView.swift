import DesignSystem
import SwiftUI

/// Renders a whole Markdown answer: headings, lists, tables, code, quotes and action buttons.
/// Actions go to `perform`; without it, they stay plain links.
struct CockpitMarkdownView: View {
    let text: String
    var perform: ((CockpitMarkdownAction) -> Void)?

    init(_ text: String, perform: ((CockpitMarkdownAction) -> Void)? = nil) {
        self.text = text
        self.perform = perform
    }

    var body: some View {
        let document = CockpitMarkdownDocument(text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(document.blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func view(for block: CockpitMarkdownDocument.Block) -> some View {
        switch block {
        case let .heading(level, text):
            CockpitMarkdownText(text)
                .font(level <= 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.bold())
                .accessibilityAddTraits(.isHeader)
        case let .paragraph(text):
            CockpitMarkdownText(text)
        case let .list(ordered, items):
            list(ordered: ordered, items: items)
        case let .code(_, text):
            ScrollView(.horizontal) {
                Text(text).font(.system(.callout, design: .monospaced)).padding(8)
            }
            .background(
                CockpitSignal.surfaceRaised,
                in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
            )
        case let .quote(text):
            CockpitMarkdownText(text).foregroundStyle(CockpitSignal.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Capsule().fill(CockpitSignal.trackOff).frame(width: 3) }
        case let .table(header, rows):
            CockpitMarkdownTable(header: header, rows: rows)
        case .rule:
            Divider()
        case let .actions(actions):
            actionRow(actions)
        }
    }

    private func list(ordered: Bool, items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let depth = item.prefix { $0 == " " }.count / 2
                let content = item.trimmingCharacters(in: .whitespaces)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !ordered {
                        Text(depth == 0 ? "•" : "◦").foregroundStyle(CockpitSignal.secondary)
                    }
                    CockpitMarkdownText(content)
                }
                .padding(.leading, CGFloat(depth) * 14)
            }
        }
    }

    /// Buttons side by side while they fit, stacked in narrow columns such as the chat. An answer's
    /// actions are offers, not the view's main action: all take the Signal capsule.
    private func actionRow(_ actions: [CockpitMarkdownAction]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: CockpitSpacing.small) { actionButtons(actions) }
            VStack(alignment: .leading, spacing: 6) { actionButtons(actions) }
        }
    }

    private func actionButtons(_ actions: [CockpitMarkdownAction]) -> some View {
        ForEach(Array(actions.enumerated()), id: \.offset) { offset, action in
            Button(action.title) { perform?(action) }
                .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: offset == 0))
                .disabled(perform == nil)
                .help(action.title)
        }
    }
}

/// A Markdown table as a real grid with a header row and aligned columns. It takes the available
/// width and lets cells wrap, so every row grows with its longest cell; inside a horizontal scroll
/// view the cells had no width to wrap to and their lines ran into the next row.
struct CockpitMarkdownTable: View {
    let header: [String]
    let rows: [[String]]

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                    Self.cell(CockpitMarkdownText(cell).font(.callout.weight(.semibold)))
                }
            }
            Divider()
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        Self.cell(CockpitMarkdownText(cell).font(.callout))
                    }
                }
                if index < rows.count - 1 {
                    Divider().opacity(0.5)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            CockpitSignal.surfaceRaised.opacity(0.5),
            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
        )
        .overlay { CockpitSignalOutline(radius: CockpitSignal.rowRadius) }
    }

    private static func cell(_ content: some View) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
