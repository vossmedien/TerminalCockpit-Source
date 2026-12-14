import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Structured decision fields rendered by `CockpitQuestionBody`: context, recommendation, per-option
/// or yes/no consequences, and visibly marked missing fields (TC#234).
struct QuestionCardFields: Equatable {
    struct OptionImpact: Equatable, Hashable {
        let key: String
        let label: String
        let consequence: String?
        let isRecommended: Bool
    }

    struct BinaryConsequences: Equatable {
        let ifYes: String?
        let ifNo: String?

        var isComplete: Bool {
            ifYes != nil && ifNo != nil
        }
    }

    enum MissingField: Equatable, Hashable {
        case context, options, recommendation, consequences
    }

    let context: String?
    let recommendation: String?
    let binaryConsequences: BinaryConsequences?
    let optionImpacts: [OptionImpact]
    let missingFields: [MissingField]

    var hasAnyOptionConsequence: Bool {
        optionImpacts.contains { $0.consequence != nil }
    }
}

/// The text and structured decision metadata of a question card: concise context up front (with full
/// conversation on demand), recommendation, per-option or yes/no consequences, and visibly marked
/// missing fields (TC#234).
struct CockpitQuestionBody: View {
    let text: CockpitQuestionText
    var fields: QuestionCardFields?
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            contextSection
            if let fields {
                QuestionCardDecisionMeta(fields: fields)
            }
        }
    }

    @ViewBuilder private var contextSection: some View {
        let ask = fields?.context ?? text.ask.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 6) {
            if isExpanded {
                ScrollView {
                    markdown(text.full, font: .callout)
                }
                .frame(maxHeight: 280)
                .fixedSize(horizontal: false, vertical: true)
            } else if !ask.isEmpty {
                markdown(ask, font: .callout.weight(.medium)).lineLimit(6)
            }
            if text.hasMore {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() }
                } label: {
                    Label(
                        isExpanded
                            ? String(localized: "Weniger", bundle: .main)
                            : String(localized: "Ganze Frage lesen", bundle: .main),
                        systemImage: isExpanded ? "chevron.up" : "chevron.down",
                    )
                }
                .buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.actionText)
            }
        }
    }

    private func markdown(_ string: String, font: Font) -> some View {
        CockpitMarkdownText(string).font(font).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Recommendation, per-option / yes-no consequences, and visibly marked missing fields in the Signal
/// "operate" style (flat raised strips, hairline border, SF Symbols, contrast >= 4.5:1; TC#234).
struct QuestionCardDecisionMeta: View {
    let fields: QuestionCardFields

    private var bannerMissingMessages: [String] {
        var messages: [String] = []
        if fields.missingFields.contains(.context) {
            messages.append("Kontext fehlt – ganze Frage in der Session öffnen.")
        }
        if fields.recommendation == nil {
            messages.append("Empfehlung fehlt – selbst abwägen oder ganze Frage lesen.")
        }
        let showsConsequenceList = fields.binaryConsequences != nil || fields.hasAnyOptionConsequence
        if !showsConsequenceList, fields.missingFields.contains(.consequences) {
            messages.append("Folge je Option fehlt – Auswirkungen vor der Antwort prüfen.")
        }
        if fields.missingFields.contains(.options) {
            messages.append("Optionen fehlen – Rückfrage direkt in der Session öffnen.")
        }
        return messages
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let recommendation = fields.recommendation {
                recommendationStrip(recommendation)
            }
            if let binary = fields.binaryConsequences {
                binaryConsequenceSection(binary)
            } else if fields.hasAnyOptionConsequence {
                optionConsequenceSection
            }
            if !bannerMissingMessages.isEmpty {
                missingStrip(bannerMissingMessages)
            }
        }
    }

    private func recommendationStrip(_ recommendation: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "star.fill").font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.doneText)
            Text(verbatim: "Empfehlung: \(recommendation)").font(.caption.weight(.semibold))
                .foregroundStyle(CockpitSignal.doneText).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 7)
        .background(shape.fill(CockpitSignal.surfaceRaised)).overlay(shape.strokeBorder(CockpitSignal.stroke))
        .accessibilityElement(children: .combine)
    }

    private func binaryConsequenceSection(_ binary: QuestionCardFields.BinaryConsequences) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "Folge bei Ja / Nein").font(.caption2.weight(.semibold))
                .foregroundStyle(CockpitSignal.secondary)
            consequenceRow(key: "Ja", label: nil, consequence: binary.ifYes)
            consequenceRow(key: "Nein", label: nil, consequence: binary.ifNo)
        }
    }

    private var optionConsequenceSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "Folge je Option").font(.caption2.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
            ForEach(fields.optionImpacts, id: \.self) { impact in
                consequenceRow(key: impact.key, label: impact.label, consequence: impact.consequence)
            }
        }
    }

    private func consequenceRow(key: String, label: String?, consequence: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: key).font(.caption2.monospacedDigit().weight(.bold)).foregroundStyle(CockpitSignal.paper)
                .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 16)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(CockpitSignal.surfaceRaised))
            if let consequence {
                Text(verbatim: label.map { "\($0) → \(consequence)" } ?? consequence).font(.caption)
                    .foregroundStyle(CockpitSignal.paper).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: "\(label.map { "\($0) → " } ?? "")Folge fehlt").font(.caption.weight(.medium))
                    .foregroundStyle(CockpitSignal.workingText).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private func missingStrip(_ messages: [String]) -> some View {
        let shape = RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(messages, id: \.self) { message in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption.weight(.semibold))
                        .foregroundStyle(CockpitSignal.workingText)
                    Text(verbatim: message).font(.caption.weight(.medium)).foregroundStyle(CockpitSignal.workingText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
        .background(shape.fill(CockpitSignal.surfaceRaised)).overlay(shape.strokeBorder(CockpitSignal.stroke))
    }
}
