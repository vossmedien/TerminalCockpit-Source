import AppKit
import CodexAPI
import DesignSystem
import Foundation
import SwiftUI

struct AccountLoginSheet: View {
    let login: ActiveAccountLogin
    let cancel: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: "person.badge.key.fill")
                    .font(.system(size: 42))
                    .foregroundStyle(CockpitSignal.info)
                Text("\(login.alias) anmelden").font(.cockpitSignal(.title2))
                challengeContent
                ProgressView(String(localized: "Warte auf Codex …", bundle: .main))
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel, action: cancel)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
            .frame(maxWidth: .infinity)
            .padding(28)
        }
        .scrollBounceBehavior(.basedOnSize)
        .cockpitResizableSheet(minWidth: 360, idealWidth: 440, minHeight: 260, idealHeight: 320)
        .onExitCommand(perform: cancel)
    }

    @ViewBuilder
    private var challengeContent: some View {
        switch login.challenge {
        case let .browser(_, authorizationURL):
            VStack(spacing: 8) {
                Text(String(localized: "Der sichere Codex-Login wurde im Browser geöffnet.", bundle: .main))
                    .foregroundStyle(CockpitSignal.secondary)
                    .multilineTextAlignment(.center)
                Link(String(localized: "Anmeldeseite erneut öffnen", bundle: .main), destination: authorizationURL)
            }
        case let .deviceCode(_, verificationURL, userCode):
            VStack(spacing: 10) {
                Text(userCode).font(.system(.title, design: .monospaced).bold())
                    .textSelection(.enabled)
                HStack {
                    Button("Code kopieren", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(userCode, forType: .string)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(CockpitIconButtonStyle())
                    .help("Code kopieren")
                    Link(String(localized: "Anmeldeseite öffnen", bundle: .main), destination: verificationURL)
                }
            }
        }
    }
}
