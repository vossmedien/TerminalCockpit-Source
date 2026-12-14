import CompanionAPI
import SwiftUI
import UIKit

/// The "Signal" look (docs/DesignReference/ios-redesign-20261031.md): colour names the recipient,
/// coral means "your turn", everything else stays flat ink. Every token follows the system's
/// light or dark appearance; text on a full colour area is always `onColor`.
enum Theme {
    /// Ground of every screen.
    static let ink = dynamic(dark: 0x0E0B14, light: 0xF6F3FA)
    /// Cards and other people's bubbles.
    static let surface = dynamic(dark: 0x1B1724, light: 0xFFFFFF)
    static let surfaceRaised = dynamic(dark: 0x272133, light: 0xECE7F3)
    /// Empty band segments and tracks.
    static let trackOff = dynamic(dark: 0x3A3347, light: 0xD6D0E0)
    /// Text on the ground, and the orchestrator's colour.
    static let paper = dynamic(dark: 0xF6F3FA, light: 0x14101C)
    /// Text on `paper`.
    static let onPaper = dynamic(dark: 0x14101C, light: 0xF6F3FA)
    static let secondary = dynamic(dark: 0xBDB6CC, light: 0x574F64)
    /// Text and symbols on every full colour area, in both appearances.
    static let onColor = fixed(0x14101C)
    /// Light symbol on an `onColor` circle, in both appearances.
    static let paperOnInk = fixed(0xF6F3FA)
    /// Only for "you are up": a button or a count, never decoration. Text on it is `onColor`.
    static let action = fixed(0xFF6A4D)
    static let actionText = dynamic(dark: 0xFF8A73, light: 0xB0341A)
    static let done = fixed(0x4FE3B0)
    static let doneText = dynamic(dark: 0x4FE3B0, light: 0x0A7557)
    static let working = fixed(0xFFC24B)
    static let workingText = dynamic(dark: 0xFFC24B, light: 0x855600)
    static let info = dynamic(dark: 0x63C8FF, light: 0x0B5F96)
    static let stroke = paper.opacity(0.09)

    /// Order and hash unchanged, so a project keeps its slot from before Signal.
    static let projectHues: [Color] = [
        fixed(0x4FE3B0), fixed(0xB79CFF), fixed(0xC8F24A), fixed(0xFFC24B), fixed(0x63C8FF), fixed(0xFF7EB6),
    ]

    /// Stable per project name, so a project keeps its colour across launches and devices.
    static func hue(for project: String) -> Color {
        var hash: UInt32 = 2_166_136_261
        for byte in project.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        return projectHues[Int(hash % UInt32(projectHues.count))]
    }

    private static func fixed(_ value: UInt32) -> Color {
        Color(uiColor: uiColor(value))
    }

    private static func dynamic(dark: UInt32, light: UInt32) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? uiColor(dark) : uiColor(light) })
    }

    private static func uiColor(_ value: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1,
        )
    }
}

extension Font {
    /// Signal's voice for numbers, titles and recipient names; follows Dynamic Type.
    static func signal(_ style: Font.TextStyle, _ weight: Font.Weight = .black) -> Font {
        .system(style, design: .rounded, weight: weight)
    }
}

/// The flat ground shared by every screen.
struct AppBackground: View {
    var body: some View {
        Theme.ink.ignoresSafeArea()
    }
}

/// Opaque content card; a tint draws its outline, never its text.
struct SurfaceCard: ViewModifier {
    var tint: Color?
    var radius: CGFloat = 26

    func body(content: Content) -> some View {
        content
            .padding(16)
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Theme.surface)
                    .overlay {
                        if let tint {
                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .strokeBorder(tint, lineWidth: 2)
                        }
                    }
            }
    }
}

extension View {
    func surfaceCard(tint: Color? = nil, radius: CGFloat = 26) -> some View {
        modifier(SurfaceCard(tint: tint, radius: radius))
    }

    /// Lists and forms on the flat ground instead of the system's grey.
    func signalList() -> some View {
        scrollContentBackground(.hidden).background(AppBackground())
    }

    /// One line in a dense row; at accessibility sizes the words wrap instead of being cut off.
    func compactLine() -> some View {
        modifier(CompactLine())
    }

    /// A symbol on a round button of fixed size stops growing with the text, or the circle cuts it.
    func fixedSymbol() -> some View {
        dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

private struct CompactLine: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content.lineLimit(typeSize.isAccessibilitySize ? nil : 1)
    }
}

/// Coloured tile with the project's initial; a chat takes the Chats colour and its own initial.
/// Fixed size at every text size: it is an identifying mark, the name stands next to it.
struct Monogram: View {
    let project: String
    var initial: String?
    var size: CGFloat = 36
    /// On a card that already has the project's colour: an ink tile with the letter in that colour.
    var isInverted = false

    var body: some View {
        Text(String((initial ?? project).prefix(1)).uppercased())
            .font(.system(size: size * 0.5, weight: .black, design: .rounded))
            .foregroundStyle(isInverted ? Theme.hue(for: project) : Theme.onColor)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.33, style: .continuous)
                    .fill(isInverted ? Theme.onColor : Theme.hue(for: project)),
            )
            .accessibilityHidden(true)
    }
}

/// A progress ring with the percentage inside; nil shows an empty track.
struct Ring: View {
    let value: Double?
    var tint = Theme.done
    var size: CGFloat = 44
    var lineWidth: CGFloat = 4
    var showsValue = true

    var body: some View {
        ZStack {
            Circle().stroke(Theme.trackOff, lineWidth: lineWidth)
            if let value {
                Circle()
                    .trim(from: 0, to: min(max(value, 0), 1))
                    .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if showsValue {
                    Text(value, format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: size * 0.26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
            } else if showsValue {
                Text("–").font(.system(size: size * 0.3)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
    }
}

extension CompanionSessionSnapshot {
    /// Tile titles like "Claude · Opus 5.5" say nothing; the goal's first sentence does.
    var headline: String {
        let generic = title.contains(" · ") || title == "Neue Session" || title.isEmpty
        guard generic else { return title }
        if let goal = shortGoal {
            return goal
        }
        if let reply = messages.last?.text, let sentence = Self.firstSentence(reply) {
            return sentence
        }
        return title
    }

    /// First sentence of the goal, at most 70 characters.
    var shortGoal: String? {
        goal.flatMap(Self.firstSentence)
    }

    static func firstSentence(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmed
        let sentence = firstLine.split(separator: ".", maxSplits: 1).first.map(String.init) ?? firstLine
        return sentence.count > 70 ? String(sentence.prefix(68)) + " …" : sentence
    }

    /// The Mac's own flag when it sends one; an older Mac's status otherwise.
    var isRunning: Bool {
        processRunning ?? (status != .stopped)
    }

    static let chatsGroup = "Chats"

    var isChatSession: Bool {
        isChat == true
    }

    /// Where it is listed: its project, or "Chats" for a chat (its helpers live there already).
    var group: String {
        isChatSession ? Self.chatsGroup : project
    }

    /// What heads its card: a chat is named by its title, anything else by its project.
    var displayName: String {
        isChatSession ? title : project
    }

    /// The card's second line; a chat's title heads the card already, so its latest reply follows.
    var lastMessageExcerpt: String {
        guard isChatSession else { return headline }
        return messages.last.flatMap { Self.firstSentence($0.text) } ?? shortGoal ?? ""
    }

    /// Projects in order, the chats after them, as in the Mac's sidebar.
    static func orderedGroups(_ names: some Sequence<String>) -> [String] {
        Set(names).sorted { ($0 == chatsGroup ? 1 : 0, $0) < ($1 == chatsGroup ? 1 : 0, $1) }
    }
}

extension CompanionSync {
    /// A chat's question asks as "Chat „Video“": its monogram takes the Chats colour and the chat's
    /// initial, the same as the chat's own card.
    func monogram(for question: CompanionQuestion) -> (project: String, initial: String?) {
        guard let session = sessions[question.sessionID], session.isChatSession else { return (question.project, nil) }
        return (session.group, session.title)
    }
}
