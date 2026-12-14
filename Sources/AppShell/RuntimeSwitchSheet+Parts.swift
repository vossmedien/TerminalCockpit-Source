import CoreDomain
import DesignSystem
import SessionFeature
import SwiftUI

extension RuntimeSwitchSheet {
    var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(String(localized: "Modell/Anbieter wechseln", bundle: .main), systemImage: "arrow.triangle.swap")
                .font(.cockpitSignal(.title2))
            Text(verbatim: "\(request.current.project) · " + SessionHandoffSourceIdentity.resolve(
                workspaceTitle: request.current.session, threadTitle: request.reference?.title ?? "",
                threadLabel: String(localized: "Thread", bundle: .main),
            ))
            .foregroundStyle(CockpitSignal.secondary)
        }
    }

    /// "Jetzt → Danach" (board `Sheets`): where the session runs and where it will run; the target card
    /// carries the paper outline because it is what the user is choosing.
    var runtimeCards: some View {
        let current = request.runtimeTarget
        let targetTitle = RuntimeProviderCatalog.title(provider) + (model.isEmpty ? "" : " · \(model)")
        return HStack(alignment: .center, spacing: CockpitSpacing.small) {
            runtimeCard(
                String(localized: "Jetzt", bundle: .main),
                title: RuntimeProviderCatalog.title(current.provider) + " · \(current.model)",
                detail: request.current.account, emphasized: false,
            )
            Image(systemName: "arrow.right").foregroundStyle(CockpitSignal.secondary).accessibilityHidden(true)
            runtimeCard(
                String(localized: "Danach", bundle: .main), title: targetTitle,
                detail: selectedAccount?.name ?? String(localized: "Account wählen", bundle: .main),
                emphasized: kind != .none && selectedAccount != nil,
            )
        }
    }

    private func runtimeCard(_ label: String, title: String, detail: String, emphasized: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased()).font(.caption2.weight(.semibold)).tracking(0.5)
                .foregroundStyle(CockpitSignal.secondary)
            Text(verbatim: title).font(.callout.weight(.semibold)).lineLimit(1)
            Text(verbatim: detail).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
        }
        .padding(CockpitSpacing.medium).frame(maxWidth: .infinity, alignment: .leading)
        .background(CockpitSignal.surface, in: .rect(cornerRadius: CockpitRadius.panel))
        .overlay {
            RoundedRectangle(cornerRadius: CockpitRadius.panel, style: .continuous)
                .strokeBorder(emphasized ? CockpitSignal.paper : CockpitSignal.stroke, lineWidth: emphasized ? 2 : 1)
        }
        .accessibilityElement(children: .combine)
    }

    var consequence: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(consequenceText, systemImage: consequenceSymbol).font(.callout)
            if kind == .account, provider != .claude, request.reference != nil {
                Toggle(
                    String(localized: "Stattdessen neue Session mit Zusammenfassung starten", bundle: .main),
                    isOn: $options.startsNewSession,
                )
            }
            if request.sourceIsActive, kind != .none {
                Picker(String(localized: "Laufender Turn", bundle: .main), selection: $options.policy) {
                    Text(String(localized: "Abschluss abwarten", bundle: .main))
                        .tag(SessionHandoffTurnPolicy.waitForCompletion)
                    Text(String(localized: "Bewusst unterbrechen", bundle: .main))
                        .tag(SessionHandoffTurnPolicy.interruptActiveTurn)
                }
            }
            Text(String(
                localized: """
                Bei „In neue Session übernehmen“ bleibt diese Kachel erhalten. \
                Ein laufender Turn wird abgewartet; die Zielsession erhält einen eigenen Verlauf.
                """,
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
        .padding(CockpitSpacing.medium).frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
    }

    var consequenceText: String {
        let name = RuntimeProviderCatalog.title(provider)
        switch kind {
        case .none: return String(localized: "Keine Änderung.", bundle: .main)
        case .model where provider == .claude:
            return String(localized: "Claude setzt dieselbe Unterhaltung mit dem neuen Modell fort.", bundle: .main)
        case .model: return String(localized: "Derselbe Thread läuft mit dem neuen Modell weiter.", bundle: .main)
        case .account where provider == .claude:
            return String(
                localized: "Eine neue Claude-Unterhaltung übernimmt Ziel und jüngsten Verlauf.",
                bundle: .main,
            )
        case .account where options.startsNewSession:
            return String(
                localized: "Eine neue Session übernimmt Ziel, letzten Plan und kurzen Verlauf.",
                bundle: .main,
            )
        case .account: return String(
                localized: "Der Thread und sein Verlauf bleiben erhalten. Das Ziel wird im neuen Account fortgesetzt.",
                bundle: .main,
            )
        case .provider where request.runtimeTarget.provider == .claude && accountID == request.originAccountID:
            return String(
                localized: """
                Die Kachel kehrt zu ihrem früheren Thread zurück, bekommt die Arbeit von Claude als \
                Übergabe, und das pausierte Goal läuft wieder an.
                """,
                bundle: .main,
            )
        case .provider:
            return String(
                localized: """
                Übergabe an \(name): Goal, letzter Plan und jüngster Verlauf gehen mit. \
                Der bisherige Verlauf bleibt erhalten.
                """,
                bundle: .main,
            )
        }
    }

    var consequenceSymbol: String {
        switch kind {
        case .none: "equal.circle"
        case .model: "cpu"
        case .account: "person.2"
        case .provider: "arrow.left.arrow.right"
        }
    }

    var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(String(localized: "Accounts verwalten …", bundle: .main)) {
                dismiss()
                manageAccounts()
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            HStack(spacing: CockpitSpacing.small) {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(String(localized: "In neue Session übernehmen …", bundle: .main)) {
                    var copyOptions = options
                    copyOptions.copiesToNewSession = true
                    copyOptions.policy = .waitForCompletion
                    beginPreview(copyOptions)
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .disabled(!models.contains { $0.id == model })
                Button(String(localized: "Wechseln", bundle: .main)) {
                    beginPreview(options)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(kind == .none || !models.contains { $0.id == model })
            }
        }
    }
}
