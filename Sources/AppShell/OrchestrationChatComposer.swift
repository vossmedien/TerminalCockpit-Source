import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Multi-line message field: Return sends, Option-Return starts a new line, ⌘Return sends too.
/// The microphone dictates into the field or sends right away; pictures and files go in as paths.
struct OrchestrationChatComposer: View {
    @Binding var draft: String
    let isSending: Bool
    let dictation: OrchestratorDictation?
    let send: (String) -> Void
    var reply: CockpitChatReplyPreview?
    var recipient = "Orchestrator"
    var isSendEnabled = true
    var requestsFocus = false
    var placeholder: String?
    /// The Agents page names the recipient in the field: an answer may go to a session instead.
    var showsRecipient = false
    /// Off where the view already shows its one coral action (the paused Agents page's "Fortsetzen"):
    /// sending is then a capsule.
    var sendsAsMainAction = true
    @Environment(\.composerDictation) private var composerDictation
    /// Identifies this composer's own dictation when it is not the orchestrator chat's.
    @State private var dictationID = UUID()
    /// A picture still being stored would otherwise join the next draft instead of this one.
    @State private var attachments = ComposerAttachmentPreparation()
    @FocusState private var isFocused: Bool

    /// Field, microphone and send share one row height (artboard `Agenten`: 36 pt).
    private static let rowHeight: CGFloat = 36

    private var lane: ComposerDictationLane? {
        dictation?.lane ?? composerDictation?.lane(for: dictationID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reply {
                CockpitChatReplyStrip(reply: reply)
            }
            if let lane, lane.showsStrip {
                OrchestrationDictationStrip(
                    controller: lane.controller, retry: lane.start,
                    title: dictation == nil ? String(localized: "Diktat an \(recipient)", bundle: .main) : nil,
                )
            } else {
                field
                if isSendEnabled {
                    Text(String(localized: "↩ senden · ⌥↩ neue Zeile", bundle: .main))
                        .font(.caption2).foregroundStyle(CockpitSignal.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(CockpitSpacing.medium)
        .onAppear {
            if requestsFocus {
                isFocused = true
            }
        }
        .onChange(of: requestsFocus) { _, focused in
            if focused {
                isFocused = true
            }
        }
        .composerDictation(lane) { text, sends in
            // The spoken words join the draft, so attached paths and typed words go out with them.
            draft = [draft.nonEmptyTrimmed, text].compactMap(\.self).joined(separator: " ")
            if sends, canSend {
                submit()
            } else {
                isFocused = true
            }
        }
    }

    private var field: some View {
        HStack(alignment: .center, spacing: CockpitSpacing.small) {
            ComposerAttachMenu(preparation: attachments, insert: attach)
            if showsRecipient {
                Text(String(localized: "An: \(recipient)", bundle: .main))
                    .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                    .padding(.horizontal, 10).frame(height: 24)
                    .background(CockpitSignal.surfaceRaised, in: Capsule())
                    .accessibilityHidden(true)
            }
            TextField(
                placeholder ?? String(localized: "Nachricht an \(recipient) …", bundle: .main),
                text: $draft, axis: .vertical,
            )
            .textFieldStyle(.plain).lineLimit(1 ... 8)
            .focused($isFocused)
            .onSubmit(submit)
            .padding(.horizontal, CockpitSpacing.medium).padding(.vertical, CockpitSpacing.small)
            .frame(minHeight: Self.rowHeight)
            // Artboard `Agenten`: a raised field, rounded like the capsules beside it; focus outlines it.
            .background(CockpitSignal.surfaceRaised, in: RoundedRectangle(cornerRadius: Self.rowHeight / 2))
            .overlay {
                RoundedRectangle(cornerRadius: Self.rowHeight / 2)
                    .strokeBorder(isFocused ? CockpitSignal.secondary : .clear)
            }
            .accessibilityLabel(String(localized: "Nachricht an \(recipient)", bundle: .main))
            .accessibilityIdentifier("chat.message.draft")
            if let lane {
                ComposerMicButton(lane: lane)
            }
            // The composer's one main action: the coral "Senden" capsule, as tall as the field.
            Button(action: submit) {
                Group {
                    if isSending {
                        ProgressView().scaleEffect(0.5).frame(width: 16, height: 16)
                    } else {
                        Text(String(localized: "Senden", bundle: .main))
                    }
                }
                .frame(minHeight: Self.rowHeight)
            }
            .sendButtonStyle(isMain: sendsAsMainAction).disabled(!canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .help(String(localized: "Senden (⌘↩)", bundle: .main))
            .accessibilityLabel(String(localized: "Nachricht senden", bundle: .main))
        }
        .composerFileDrop(preparation: attachments, insert: attach)
    }

    private func attach(_ urls: [URL]) {
        guard let text = ComposerAttachmentText.appending(urls, to: draft) else { return }
        draft = text
        isFocused = true
    }

    private var canSend: Bool {
        isSendEnabled && !isSending && !attachments.isAttaching && draft.nonEmptyTrimmed != nil
    }

    private func submit() {
        guard canSend else { return }
        let text = draft
        draft = ""
        send(text)
    }
}

private extension View {
    @ViewBuilder
    func sendButtonStyle(isMain: Bool) -> some View {
        if isMain {
            buttonStyle(CockpitSignalActionButtonStyle())
        } else {
            buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
    }
}
