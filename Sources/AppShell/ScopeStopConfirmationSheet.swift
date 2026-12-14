import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Asks before a session or project stops, shows what it covers, and reports what was stopped.
struct ScopeStopPresentation: ViewModifier {
    let perform: @MainActor (CockpitScopeStopCenter.Request) -> Void
    @State private var center = CockpitScopeStopCenter.shared

    func body(content: Content) -> some View {
        content
            .cockpitSheet(item: $center.pending) { request in
                ScopeStopConfirmationSheet(request: request, cancel: { center.pending = nil }, confirm: { confirmed in
                    center.pending = nil
                    perform(confirmed)
                })
            }
            .alert(
                center.outcome.map { String(localized: "\($0.title) gestoppt", bundle: .main) } ?? "",
                isPresented: Binding(get: { center.outcome != nil }, set: {
                    if !$0 {
                        center.outcome = nil
                    }
                }),
                presenting: center.outcome,
            ) { _ in
                Button(String(localized: "OK", bundle: .main)) { center.outcome = nil }
            } message: { outcome in
                Text(Self.report(outcome))
            }
    }

    static func report(_ outcome: CockpitScopeStopCenter.Outcome) -> String {
        var lines = [String(localized: "Gestoppt: \(outcome.stopped.count) Sessions und Worker.", bundle: .main)]
        if outcome.paused > 0 {
            lines.append(String(localized: "Pausiert: \(outcome.paused) geplante Läufe.", bundle: .main))
        }
        lines.append(outcome.failed == 0
            ? String(localized: "Nicht gestoppt: 0.", bundle: .main)
            : String(localized: "Nicht bestätigt beendet: \(outcome.failed). Die Sperre bleibt aktiv.", bundle: .main))
        if outcome.persistenceFailed {
            lines.append(String(localized: "Die Sperre konnte nicht dauerhaft gespeichert werden.", bundle: .main))
        }
        return lines.joined(separator: "\n")
    }
}

struct ScopeStopConfirmationSheet: View {
    let request: CockpitScopeStopCenter.Request
    let cancel: () -> Void
    let confirm: (CockpitScopeStopCenter.Request) -> Void
    @State private var includesWorkers = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(String(localized: "\(request.title) stoppen?", bundle: .main), systemImage: "stop.circle.fill")
                .font(.cockpitSignal(.title3))
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(summary).foregroundStyle(CockpitSignal.secondary)
                    if case .session = request.scope, request.workers > 0 {
                        Toggle(
                            String(localized: "Auch Worker dieser Session stoppen", bundle: .main),
                            isOn: $includesWorkers,
                        )
                    }
                    Text(String(
                        localized: "Bleibt nach einem Neustart gestoppt, bis du „Fortsetzen“ wählst.",
                        bundle: .main,
                    ))
                    .font(.callout).foregroundStyle(CockpitSignal.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            HStack {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel, action: cancel)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Stoppen", bundle: .main), role: .destructive) { confirm(confirmed) }
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .cockpitResizableSheet(minWidth: 360, idealWidth: 460, minHeight: 180, idealHeight: 230)
    }

    private var summary: String {
        var parts = [String(localized: "\(request.sessions) Sessions", bundle: .main)]
        if request.workers > 0 {
            parts.append(String(localized: "\(request.workers) Worker", bundle: .main))
        }
        parts.append(String(localized: "\(request.processes) Prozesse", bundle: .main))
        if request.schedules > 0 {
            parts.append(String(localized: "\(request.schedules) geplante Läufe pausieren", bundle: .main))
        }
        return parts.joined(separator: " · ")
    }

    /// Deselecting the workers narrows a session stop to the session itself.
    private var confirmed: CockpitScopeStopCenter.Request {
        guard case let .session(id, _) = request.scope, !includesWorkers else { return request }
        return .init(
            scope: .session(id, includesWorkers: false), title: request.title, sessions: request.sessions,
            workers: 0, processes: request.processes, schedules: request.schedules,
        )
    }
}
