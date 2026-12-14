import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// One calm answer field for popups, open questions and the timeline: a raised Signal input with the
/// coral send capsule (answering is the view's one main action), instead of the system field.
/// Pictures and files go in as paths; the microphone dictates into the field or sends.
struct CockpitReplyComposer: View {
    let placeholder: String
    @Binding var text: String
    /// The focus outline; the send capsule always stays coral.
    var tint: Color = CockpitSignal.action
    var isSending = false
    /// Off where the words are read as a decision: a file name like "claude-error.png" would pick a provider.
    var allowsAttachments = true
    let send: () -> Void
    @Environment(\.composerDictation) private var dictation
    @State private var dictationID = UUID()
    /// A picture still being stored would otherwise join the next draft instead of this one.
    @State private var attachments = ComposerAttachmentPreparation()
    @FocusState private var isFocused: Bool

    private var lane: ComposerDictationLane? {
        dictation?.lane(for: dictationID)
    }

    var body: some View {
        // A stable container: on a Group the dictation's onDisappear would reach the field that the
        // recording strip replaces and cancel the dictation it just started.
        VStack(spacing: 0) {
            if let lane, lane.showsStrip {
                OrchestrationDictationStrip(
                    controller: lane.controller, retry: lane.start,
                    title: String(localized: "Diktat in das Antwortfeld", bundle: .main),
                )
            } else {
                field
            }
        }
        .composerDictation(lane) { spoken, sends in
            text = [text.nonEmptyTrimmed, spoken].compactMap(\.self).joined(separator: " ")
            if sends, canSend {
                send()
            } else {
                isFocused = true
            }
        }
    }

    private var field: some View {
        HStack(alignment: .center, spacing: 8) {
            TextField(placeholder, text: $text, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1 ... 5)
                .focused($isFocused)
                .onSubmit {
                    if canSend {
                        send()
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(
                    CockpitSignal.surfaceRaised,
                    in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
                )
                .overlay {
                    if isFocused {
                        RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
                            .strokeBorder(tint.opacity(0.6))
                    } else {
                        CockpitSignalOutline(radius: CockpitSignal.rowRadius)
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: isFocused)
            if allowsAttachments {
                ComposerAttachMenu(preparation: attachments, insert: attach)
            }
            if let lane {
                ComposerMicButton(lane: lane)
            }
            Button(action: send) {
                Group {
                    if isSending {
                        ProgressView().scaleEffect(0.5).frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "arrow.up").font(.callout.weight(.bold))
                    }
                }
                .frame(minWidth: 16)
            }
            .buttonStyle(CockpitSignalActionButtonStyle()).disabled(!canSend)
            .help(String(localized: "Senden", bundle: .main))
            .accessibilityLabel(String(localized: "Senden", bundle: .main))
        }
        .composerFileDrop(isEnabled: allowsAttachments, preparation: attachments, insert: attach)
    }

    private var canSend: Bool {
        !isSending && !attachments.isAttaching && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func attach(_ urls: [URL]) {
        guard allowsAttachments, let joined = ComposerAttachmentText.appending(urls, to: text) else { return }
        text = joined
        isFocused = true
    }
}
