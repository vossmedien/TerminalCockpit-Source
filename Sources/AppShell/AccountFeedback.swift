import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import Observation
import ReleaseChannelFeature
import SwiftUI
import UsageFeature

/// What a check or an action in the account window ended with, kept per card until the next one:
/// "Gültig · geprüft 11:14", "Ungültig: …" or "Nicht erreichbar" with the next step.
struct AccountFeedbackResult: Equatable {
    enum Kind: Equatable { case success, warning, failure }

    let kind: Kind
    let text: String
    var nextStep: String?
    var at = Date()
    /// A check names its time as "geprüft"; an action (saved, removed, added) only its time.
    var isCheck = true
}

/// Shared by every card of the account window and kept while the app runs, so reopening the window
/// still shows the last result. A card's key is stable: "key:<entry>", "account:<uuid>", "sheet".
@MainActor
@Observable
final class AccountFeedback {
    static let shared = AccountFeedback()
    private(set) var running = Set<String>()
    private(set) var results: [String: AccountFeedbackResult] = [:]

    /// One check per card at a time; a second press while it runs does nothing.
    func run(_ key: String, _ check: @MainActor () async -> AccountFeedbackResult) async {
        guard running.insert(key).inserted else { return }
        defer { running.remove(key) }
        let result = await check()
        // A closed window cancels its work; its late answer is not adopted.
        guard !Task.isCancelled else { return }
        results[key] = result
    }

    func report(_ key: String, _ result: AccountFeedbackResult?) {
        results[key] = result
    }

    static func accountKey(_ id: AccountID) -> String {
        "account:" + id.rawValue.uuidString
    }
}

extension AccountFeedbackResult {
    static func success(_ text: String, check: Bool = true) -> Self {
        .init(kind: .success, text: text, isCheck: check)
    }

    static func failure(_ text: String, next: String?, check: Bool = true) -> Self {
        .init(kind: .failure, text: text, nextStep: next, isCheck: check)
    }

    /// The answer of a provider's usage or balance read for a key or an account.
    static func usage(
        _ state: AccountUsageState?, now: Date = Date(), invalidNext: String,
        valid: String = String(localized: "Gültig", bundle: .main),
    ) -> Self {
        switch state {
        case let .fresh(snapshot)?:
            .success(([valid] + facts(snapshot, now: now)).joined(separator: " · "))
        case let .stale(snapshot)?:
            .init(
                kind: .warning,
                text: ([String(localized: "\(valid), Stand nicht aktuell", bundle: .main)] + facts(snapshot, now: now))
                    .joined(separator: " · "),
                nextStep: String(localized: "Später erneut prüfen.", bundle: .main),
            )
        case let .authRequired(message)?:
            .failure(String(localized: "Ungültig: \(message)", bundle: .main), next: invalidNext)
        case let .unavailable(message)?:
            .failure(
                String(localized: "Nicht erreichbar: \(message)", bundle: .main),
                next: state?.recoveryNextAction,
            )
        case .loading?, nil:
            .failure(
                String(localized: "Nicht erreichbar: keine Antwort des Anbieters.", bundle: .main),
                next: String(localized: "Netzwerk prüfen, dann erneut prüfen.", bundle: .main),
            )
        }
    }

    /// One authenticated provider read, bounded: a keychain or network read that never answers ends
    /// as "nicht erreichbar" after 20 s instead of leaving the card checking. Its task may finish later.
    static func bounded(_ read: @escaping @Sendable () async throws -> Int?) async -> Self {
        let outcome: Result<Int?, any Error>? = await UsageDeadline.first(within: .seconds(20)) {
            do {
                return try await .success(read())
            } catch {
                return .failure(error)
            }
        }
        switch outcome {
        case let .success(status)?:
            return .httpStatus(status)
        case let .failure(error)?:
            return .failure(
                String(localized: "Nicht erreichbar: \(error.localizedDescription)", bundle: .main),
                next: String(localized: "Netzwerk prüfen, dann erneut prüfen.", bundle: .main),
            )
        case nil:
            return .failure(
                String(localized: "Nicht erreichbar: keine Antwort des Anbieters.", bundle: .main),
                next: String(localized: "Netzwerk prüfen, dann erneut prüfen.", bundle: .main),
            )
        }
    }

    /// The HTTP answer of a provider's authenticated read; `nil` means no key is stored.
    static func httpStatus(_ status: Int?) -> Self {
        guard let status else {
            return .failure(
                String(localized: "Kein Schlüssel hinterlegt.", bundle: .main),
                next: String(localized: "Schlüssel eintragen und speichern.", bundle: .main),
            )
        }
        switch status {
        case 200 ..< 300:
            return .success(String(localized: "Gültig", bundle: .main))
        case 401, 403:
            return .failure(
                String(localized: "Ungültig: Der Anbieter lehnt den Schlüssel ab (HTTP \(status)).", bundle: .main),
                next: String(localized: "Schlüssel in der Anbieter-Konsole prüfen und „Ersetzen“.", bundle: .main),
            )
        default:
            return .failure(
                String(localized: "Nicht erreichbar: HTTP \(status).", bundle: .main),
                next: String(localized: "Später erneut prüfen.", bundle: .main),
            )
        }
    }

    private static func facts(_ snapshot: AccountUsageSnapshot, now: Date) -> [String] {
        var facts: [String] = []
        if let remaining = snapshot.remainingPercent(at: now) {
            facts.append(String(localized: "Kontingent \(UsageQuota.wholePercent(remaining)) % frei", bundle: .main))
        }
        if let balance = snapshot.creditBalance, balance.isQueryable, let amount = balance.amounts.first {
            let value = amount.total.formatted(.currency(code: amount.currency))
            facts.append(balance.isSpend
                ? String(localized: "Ausgaben im Monat \(value)", bundle: .main)
                : String(localized: "Guthaben \(value)", bundle: .main))
        }
        return facts
    }
}

/// The card's progress while a check runs, then its result with time and the next step.
struct AccountFeedbackLine: View {
    let key: String
    var runningText = String(localized: "Prüfung läuft …", bundle: .main)
    private var feedback: AccountFeedback {
        .shared
    }

    var body: some View {
        if feedback.running.contains(key) {
            HStack(spacing: 6) {
                AccountBusyIndicator()
                Text(runningText).foregroundStyle(.secondary)
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("accounts.feedback.running")
        } else if let result = feedback.results[key] {
            VStack(alignment: .leading, spacing: 2) {
                Label(Self.line(result), systemImage: Self.symbol(result.kind))
                    .foregroundStyle(Self.role(result.kind).text)
                if let next = result.nextStep {
                    Text(String(localized: "Nächster Schritt: \(next)", bundle: .main)).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .copyableText(Self.copyText(result))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("accounts.feedback.result")
        }
    }

    /// The line and the next step as the context menu copies them (TC#419).
    static func copyText(_ result: AccountFeedbackResult) -> String {
        let next = result.nextStep.map { String(localized: "Nächster Schritt: \($0)", bundle: .main) }
        return [line(result), next].compactMap(\.self).joined(separator: "\n")
    }

    static func line(_ result: AccountFeedbackResult) -> String {
        let time = result.at.formatted(date: .omitted, time: .shortened)
        return result.isCheck
            ? String(localized: "\(result.text) · geprüft \(time)", bundle: .main)
            : String(localized: "\(result.text) · \(time)", bundle: .main)
    }

    private static func symbol(_ kind: AccountFeedbackResult.Kind) -> String {
        switch kind {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failure: "xmark.octagon.fill"
        }
    }

    static func role(_ kind: AccountFeedbackResult.Kind) -> CockpitSignal.Role {
        switch kind {
        case .success: .done
        case .warning: .working
        case .failure: .error
        }
    }
}

/// The outcome of the window's last action (add, connect, sign in, remove, rename), visible above the
/// list until dismissed or replaced; failures in the error role with their reason.
struct AccountNoticeBanner: View {
    let text: String
    let failed: Bool
    let at: Date
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: failed ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(role.text)
            Text(text).foregroundStyle(CockpitSignal.paper).fixedSize(horizontal: false, vertical: true)
            Text(at.formatted(date: .omitted, time: .shortened)).foregroundStyle(CockpitSignal.secondary)
            Spacer(minLength: 0)
            Button(String(localized: "Ausblenden", bundle: .main), systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                .help(String(localized: "Ausblenden", bundle: .main))
        }
        .font(.callout)
        .padding(.horizontal, CockpitSpacing.medium).padding(.vertical, CockpitSpacing.small)
        .frame(minHeight: 44)
        .cockpitSignalCard(tint: role.text, padding: 0)
        .padding(.horizontal, 20).padding(.top, CockpitSpacing.small)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("accounts.notice")
    }

    private var role: CockpitSignal.Role {
        failed ? .error : .done
    }
}

/// The account's state at a glance in the card's header ("Angemeldet", "Anmeldung nötig").
struct AccountStatusChip: View {
    enum Tone { case ok, attention, problem, neutral }

    let text: String
    let tone: Tone

    var body: some View {
        CockpitSignalBadge(text, role: role)
            .accessibilityLabel(String(localized: "Status: \(text)", bundle: .main))
    }

    private var role: CockpitSignal.Role {
        switch tone {
        case .ok: .done
        case .attention: .working
        case .problem: .error
        case .neutral: .muted
        }
    }
}

extension View {
    /// Direction B of the accounts board: every account and key is one card on the sheet's background.
    func accountCard() -> some View {
        padding(CockpitSpacing.medium)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cockpitSignalSurface(radius: CockpitRadius.panel)
    }
}

/// "Status prüfen" beside its progress or result, as every card shows it.
struct AccountCheckRow: View {
    let key: String
    let label: String
    let check: () -> Void
    var runningText = String(localized: "Prüfung läuft …", bundle: .main)
    var identifier = "accounts.check"

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button(String(localized: "Status prüfen", bundle: .main), action: check)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .disabled(AccountFeedback.shared.running.contains(key))
                .accessibilityLabel(String(localized: "Status von \(label) prüfen", bundle: .main))
                .accessibilityIdentifier(identifier)
            AccountFeedbackLine(key: key, runningText: runningText)
        }
    }
}
