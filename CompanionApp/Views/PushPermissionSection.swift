import SwiftUI
import UIKit
import UserNotifications

/// Shows the device's real notification permission. CloudKit sync alone cannot prove banners.
struct PushPermissionSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var authorization: UNAuthorizationStatus?
    @State private var alertsEnabled = false
    @State private var soundEnabled = false
    @State private var error: String?
    @State private var previewsEnabled = false
    @State private var previewStorageAvailable = false

    var body: some View {
        Section("Mitteilungen") {
            LabeledContent("iPhone-Berechtigung", value: statusText)
            if authorization == .notDetermined {
                Button("Mitteilungen erlauben", systemImage: "bell.badge") { requestPermission() }
            } else if authorization != nil {
                Button("Mitteilungen verwalten", systemImage: "gear") { openNotificationSettings() }
            }
            Toggle("Konkrete Vorschau", isOn: Binding(
                get: { previewsEnabled }, set: { setPreviews($0) },
            ))
            .disabled(!previewStorageAvailable)
            Text(
                """
                Zeigt Session, Thema, Frage und Auswahlmöglichkeiten auch in iOS-Mitteilungen. \
                Ohne diese ausdrückliche Freigabe bleiben Inhalte verborgen. \
                Die Banner-Berechtigung ist davon unabhängig.
                """,
            )
            .font(.footnote).foregroundStyle(.secondary)
            if let error {
                Text(error).font(.footnote).foregroundStyle(Theme.paper)
            }
            Text("Für Rückfragen als Banner und mit Ton müssen Mitteilungen auf diesem iPhone erlaubt sein.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .task { await refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await refresh() }
            }
        }
    }

    private var statusText: String {
        switch authorization {
        case .none: return "Wird geprüft …"
        case .notDetermined: return "Noch nicht angefragt"
        case .denied: return "Ausgeschaltet"
        case .provisional: return "Nur still zugestellt"
        case .authorized, .ephemeral:
            if !alertsEnabled {
                return "Banner ausgeschaltet"
            }
            return soundEnabled ? "Banner und Ton erlaubt" : "Banner erlaubt, Ton ausgeschaltet"
        @unknown default: return "Bitte in iOS prüfen"
        }
    }

    private func refresh() async {
        let preferences = UserDefaults(suiteName: CompanionNotificationPrivacy.groupID)
        previewStorageAvailable = preferences != nil
        previewsEnabled = CompanionPreviewPreference.read(preferences)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorization = settings.authorizationStatus
        alertsEnabled = settings.alertSetting == .enabled
        soundEnabled = settings.soundSetting == .enabled
    }

    private func setPreviews(_ enabled: Bool) {
        do {
            try CompanionPreviewPreference.write(
                enabled, to: UserDefaults(suiteName: CompanionNotificationPrivacy.groupID),
            )
            previewsEnabled = enabled
            Task {
                let categories = await CompanionNotificationCategories.keptCategories()
                guard CompanionPreviewPreference.read(
                    UserDefaults(suiteName: CompanionNotificationPrivacy.groupID),
                ) == enabled else { return }
                UNUserNotificationCenter.current().setNotificationCategories(categories)
            }
        } catch {
            previewsEnabled = false
            self.error = String(localized: "Die Vorschauwahl konnte nicht gespeichert werden.")
        }
    }

    private func requestPermission() {
        Task {
            do {
                _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                UIApplication.shared.registerForRemoteNotifications()
                await refresh()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func openNotificationSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

/// Uses the existing explicit typed preference; no OS permission or pairing action grants it.
enum CompanionPreviewPreference {
    enum Failure: Error { case unavailable }

    static func read(_ preferences: UserDefaults?) -> Bool {
        preferences.map(CompanionNotificationPrivacy.allowsPreviews(in:)) ?? false
    }

    static func write(_ enabled: Bool, to preferences: UserDefaults?) throws {
        guard let preferences else { throw Failure.unavailable }
        // An equal NSNumber (1 for true) would otherwise stay; only a stored Bool counts as opt-in.
        preferences.removeObject(forKey: CompanionNotificationPrivacy.previewOptInKey)
        preferences.set(enabled, forKey: CompanionNotificationPrivacy.previewOptInKey)
        guard read(preferences) == enabled else { throw Failure.unavailable }
    }
}
