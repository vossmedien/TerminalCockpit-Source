import CockpitInboxFeature
import CoreDomain
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// What the badge menu can change in a session; set by the main window.
struct SessionRuntimeControl {
    var models: @MainActor (SessionID) async -> [RuntimeModelChoice]
    var isClaude: @MainActor (SessionID) -> Bool
    var provider: @MainActor (SessionID) -> RuntimeProviderID
    var select: @MainActor (SessionID, _ model: String, _ effort: String?) -> Void
    var setFast: @MainActor (SessionID, Bool) -> Void
    var setUltracode: @MainActor (SessionID, Bool) -> Void
}

extension EnvironmentValues {
    @Entry var sessionRuntimeControl: SessionRuntimeControl?
}

/// The session's model, effort, Fast mode and ultracode at a glance; a click switches them.
struct SessionRuntimeBadge: View {
    let sessionID: SessionID
    @Environment(\.sessionRuntimeControl) private var control
    @State private var models: [RuntimeModelChoice] = []

    var body: some View {
        if let info = SessionRuntimeMonitor.shared.info(for: sessionID) {
            Menu {
                if let control {
                    SessionRuntimeMenu(sessionID: sessionID, info: info, models: models, control: control)
                }
            } label: {
                CockpitSignalBadge(info.label, systemImage: info.confirmedFast == true ? "bolt.fill" : "cpu")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "Modell, Denkstufe und Fast-Modus dieser Session", bundle: .main))
            .task(id: info.model) {
                models = await control?.models(sessionID) ?? []
            }
        }
    }
}

/// Model first, then the effort of the running model, then the speed switches.
private struct SessionRuntimeMenu: View {
    let sessionID: SessionID
    let info: SessionRuntimeInfo
    let models: [RuntimeModelChoice]
    let control: SessionRuntimeControl

    private var current: RuntimeModelChoice? {
        models.first { $0.title == info.model || $0.id == info.model }
    }

    var body: some View {
        Section(String(localized: "Modell", bundle: .main)) {
            ForEach(models, id: \.id) { choice in
                Button {
                    let effort = info.effort.flatMap { choice.efforts.contains($0) ? $0 : nil } ?? choice.defaultEffort
                    control.select(sessionID, choice.id, effort)
                } label: {
                    checked(choice.title, choice.id == current?.id)
                }
            }
        }
        if let current {
            Menu(String(localized: "Denkstufe", bundle: .main)) {
                ForEach(current.efforts.filter { $0 != "ultracode" }, id: \.self) { effort in
                    Button { control.select(sessionID, current.id, effort) } label: {
                        checked(effort, effort == info.effort)
                    }
                }
            }
        }
        let providerID = control.provider(sessionID)
        let descriptor = RuntimeProviderDescriptor.of(providerID)
        if descriptor?.supportsFastMode != false {
            Divider()
            if let fast = info.confirmedFast {
                Toggle(String(localized: "Fast-Modus", bundle: .main), isOn: Binding(
                    get: { fast }, set: { control.setFast(sessionID, $0) },
                ))
            } else {
                Menu(String(localized: "Fast: Unbekannt", bundle: .main)) {
                    Button(String(localized: "Fast: An", bundle: .main)) { control.setFast(sessionID, true) }
                    Button(String(localized: "Fast: Aus", bundle: .main)) { control.setFast(sessionID, false) }
                }
            }
        }
        if control.isClaude(sessionID) {
            Toggle("Ultracode", isOn: Binding(get: { info.ultracode }, set: { control.setUltracode(sessionID, $0) }))
        }
        Text(runtimeNote(for: providerID))
    }

    private func runtimeNote(for providerID: RuntimeProviderID) -> String {
        switch providerID {
        case .claude:
            Self.claudeNote
        case .antigravity:
            Self.antigravityNote
        case .openCode:
            Self.openCodeNote
        default:
            Self.codexNote
        }
    }

    private static let claudeNote = String(
        localized: "Modell, Denkstufe und Fast-Modus starten Claude mit --resume neu.", bundle: .main,
    )
    private static let codexNote = String(
        localized: "Codex übernimmt die Wahl ab dem nächsten Turn, sonst per Neustart mit resume.", bundle: .main,
    )
    private static let antigravityNote = String(
        localized: "Antigravity startet die Kachel mit dem gewählten Gemini-Modell und der Denkstufe neu.",
        bundle: .main,
    )
    private static let openCodeNote = String(
        localized: "OpenCode übernimmt die Modellwahl über seine konfigurierte CLI-Sitzung.", bundle: .main,
    )

    @ViewBuilder
    private func checked(_ title: String, _ isOn: Bool) -> some View {
        if isOn {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}
