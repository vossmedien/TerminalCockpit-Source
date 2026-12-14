import CompanionAPI
import SwiftUI

/// The number counts what this iPhone can answer; below it, how that divides.
struct NowHeadline: View {
    let queue: QuestionQueue
    @Environment(\.dynamicTypeSize) private var typeSize

    private var parts: String {
        let decisions = queue.decisionCount
        let questions = queue.here.count - decisions
        return [
            decisions == 0 ? nil : String(localized: "\(decisions) zum Entscheiden"),
            questions == 0 ? nil : String(localized: "\(questions) zum Beantworten"),
        ].compactMap(\.self).joined(separator: " · ")
    }

    var body: some View {
        let count = queue.here.count
        if count == 0 {
            Text("Alles ruhig").font(.signal(.largeTitle)).accessibilityAddTraits(.isHeader)
        } else {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
            layout {
                Text(count, format: .number).font(.system(size: 64, weight: .black, design: .rounded))
                    .foregroundStyle(Theme.actionText).contentTransition(.numericText())
                VStack(alignment: .leading, spacing: 2) {
                    Text(count == 1 ? "wartet auf dich" : "warten auf dich").font(.signal(.title2))
                    Text(verbatim: parts).font(.footnote).foregroundStyle(Theme.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("now.waiting")
        }
    }
}

/// The question in front, the way to its neighbours (swipe, arrows) and the rest of the queue, each
/// one tap away. The arrows stand above the card: cards differ in height, and below it the arrows moved
/// away under the finger with every page.
struct NowQuestionPager: View {
    let queue: QuestionQueue
    let front: Int
    let show: (Int) -> Void
    @Environment(CompanionRouter.self) private var router
    @State private var showsAll = false

    /// The questions after the one in front, then the ones before it.
    private var others: [(index: Int, question: CompanionQuestion)] {
        let all = queue.here.enumerated().map { (index: $0.offset, question: $0.element) }
        return Array(all[(front + 1)...] + all[..<front])
    }

    var body: some View {
        let question = queue.here[front]
        if queue.here.count > 1 {
            controls
        }
        QuestionCard(question: question, style: .hero) { router.answeringQuestionID = question.questionID }
            .id(question.questionID + (question.pageKey ?? ""))
            .transition(.opacity)
            // Beside the scroll view's own drag, not instead of it: only a clearly sideways one turns the page.
            .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded(turn))
        if queue.here.count > 1 {
            queueList
        }
    }

    private func turn(_ drag: DragGesture.Value) {
        let width = drag.translation.width
        guard abs(width) > 60, abs(width) > 2 * abs(drag.translation.height) else { return }
        show(front + (width < 0 ? 1 : -1))
    }

    private var controls: some View {
        HStack(spacing: 18) {
            arrow("chevron.left", label: "Vorherige Frage", identifier: "now.previousQuestion", to: front - 1)
            Text("\(front + 1) von \(queue.here.count)").font(.subheadline.weight(.bold)).monospacedDigit()
                .accessibilityIdentifier("question.position")
            arrow("chevron.right", label: "Nächste Frage", identifier: "now.nextQuestion", to: front + 1)
        }
        .frame(maxWidth: .infinity)
    }

    private func arrow(_ symbol: String, label: LocalizedStringKey, identifier: String, to index: Int) -> some View {
        let isPossible = queue.here.indices.contains(index)
        return Button { show(index) } label: {
            Image(systemName: symbol).font(.subheadline.weight(.bold)).fixedSymbol()
                .foregroundStyle(isPossible ? Theme.paper : Theme.secondary.opacity(0.5))
                .frame(width: 44, height: 44).background(Circle().fill(Theme.surface))
        }
        .buttonStyle(.plain)
        .disabled(!isPossible)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private var queueList: some View {
        let rows = showsAll ? others : Array(others.prefix(3))
        return VStack(alignment: .leading, spacing: 8) {
            Text("Danach").font(.signal(.title3)).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(rows, id: \.question.questionID) { row in
                    Button { show(row.index) } label: { QuestionQueueRow(question: row.question) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("now.queue.\(row.question.questionID)")
                    if row.question.questionID != rows.last?.question.questionID || others.count > 3 {
                        Divider().overlay(Theme.stroke)
                    }
                }
                if others.count > 3 {
                    Button { withAnimation(.snappy(duration: 0.2)) { showsAll.toggle() } } label: {
                        HStack {
                            Text(showsAll ? "Weniger zeigen" : "\(others.count - 3) weitere")
                            Spacer()
                            Image(systemName: showsAll ? "chevron.up" : "chevron.down").fixedSymbol()
                        }
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
                        .frame(minHeight: 48).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("now.queue.more")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Theme.surface))
        }
    }
}

/// A waiting question in one row: whose, what it asks, and what answers it.
struct QuestionQueueRow: View {
    let question: CompanionQuestion
    @Environment(CompanionSync.self) private var sync

    /// What a tap on its card will take, where that is more than words.
    private var hint: String? {
        if question.acceptsBoardVerdict {
            return String(localized: "Prüfen")
        }
        if question.acceptsDecision {
            return String(localized: "Freigabe")
        }
        let options = question.offersChoices ? (question.choices ?? []).count : (question.textOptions ?? []).count
        return options == 0 ? nil : String(localized: "\(options) Optionen")
    }

    var body: some View {
        let monogram = sync.monogram(for: question)
        HStack(spacing: 12) {
            Monogram(project: monogram.project, initial: monogram.initial, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: question.hasReadableAsk ? question.ask : question.unreadableAskNote)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.paper).compactLine()
                HStack(spacing: 5) {
                    if let shortID = question.displayShortID {
                        Text(verbatim: shortID).font(.caption.monospaced().weight(.bold)).monospacedDigit()
                            .foregroundStyle(Theme.paper).lineLimit(1).fixedSize()
                            .accessibilityLabel(String(localized: "Rückfrage \(shortID)"))
                        Text(verbatim: "·").font(.caption).foregroundStyle(Theme.secondary).accessibilityHidden(true)
                    }
                    Text(verbatim: "\(question.project) · \(question.askedAt.age())")
                        .font(.caption).foregroundStyle(Theme.secondary).compactLine()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let hint {
                Text(verbatim: hint).font(.caption.weight(.bold)).foregroundStyle(Theme.actionText)
                    .lineLimit(1).fixedSize()
            }
        }
        .frame(minHeight: 60)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Questions asked in board issues: one row on "Jetzt" instead of a card each.
struct TicketQuestionsRow: View {
    let tickets: [CompanionQuestion]
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: "list.bullet.rectangle").font(.subheadline.weight(.bold)).fixedSymbol()
                    .foregroundStyle(Theme.secondary).frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Theme.surfaceRaised))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tickets.count == 1 ? "1 Frage zu einem Ticket" : "\(tickets.count) Fragen zu Tickets")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.paper)
                    if let oldest = tickets.last {
                        Text("Antwort als Kommentar im Issue · älteste \(oldest.askedAt.age())")
                            .font(.caption).foregroundStyle(Theme.secondary).compactLine()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.footnote.weight(.bold)).fixedSymbol()
                    .foregroundStyle(Theme.secondary).accessibilityHidden(true)
            }
            .padding(.horizontal, 14).frame(minHeight: 60)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Theme.surface))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("now.tickets")
    }
}

/// The ticket questions as a list. Each opens its issue, where the answer is a comment; hiding takes
/// them off this iPhone only.
struct TicketQuestionsView: View {
    @Environment(CompanionCommands.self) private var commands
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        let tickets = commands.questionQueue().tickets
        NavigationStack {
            List {
                Section {
                    ForEach(tickets) { question in
                        Button { question.boardIssueURL.map { openURL($0) } } label: {
                            TicketQuestionRow(question: question)
                        }
                        .buttonStyle(.plain)
                        .disabled(question.boardIssueURL == nil)
                        .swipeActions {
                            Button("Ausblenden", systemImage: "eye.slash") { commands.hide(question, done: true) }
                        }
                        .accessibilityIdentifier("tickets.row.\(question.questionID)")
                    }
                } footer: {
                    Text("""
                    Ein Tipp öffnet das Issue auf GitHub; die Antwort ist dort ein Kommentar. \
                    Ausblenden gilt nur für dieses iPhone, die Fragen bleiben offen.
                    """)
                }
            }
            .signalList()
            .overlay {
                if tickets.isEmpty {
                    ContentUnavailableView("Keine Fragen zu Tickets", systemImage: "checkmark.seal")
                }
            }
            .navigationTitle("Fragen zu Tickets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Schließen") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                if !tickets.isEmpty {
                    Button { tickets.forEach { commands.hide($0, done: true) } } label: {
                        Text("Alle \(tickets.count) ausblenden").font(.body.weight(.bold))
                            .foregroundStyle(Theme.paper).frame(maxWidth: .infinity, minHeight: 52)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surfaceRaised),
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("tickets.hideAll")
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(.bar)
                }
            }
        }
    }
}

private struct TicketQuestionRow: View {
    let question: CompanionQuestion

    var body: some View {
        HStack(spacing: 12) {
            Monogram(project: question.project, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: question.ask).font(.subheadline.weight(.semibold)).lineLimit(2)
                HStack(spacing: 5) {
                    if let shortID = question.displayShortID {
                        Text(verbatim: shortID).font(.caption.monospaced().weight(.bold)).monospacedDigit()
                            .foregroundStyle(Theme.paper).lineLimit(1).fixedSize()
                            .accessibilityLabel(String(localized: "Rückfrage \(shortID)"))
                        Text(verbatim: "·").font(.caption).foregroundStyle(Theme.secondary).accessibilityHidden(true)
                    }
                    Text(verbatim: "\(question.project) \(question.boardIssueNumber ?? "") · \(question.askedAt.age())")
                        .font(.caption).foregroundStyle(Theme.secondary).compactLine()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.up.right").font(.footnote.weight(.bold)).foregroundStyle(Theme.secondary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Öffnet das Issue auf GitHub.")
    }
}
