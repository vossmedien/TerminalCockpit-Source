import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import SwiftUI

/// A session's role ("Lead", "Review", "Tests") and colour, to tell several sessions of one
/// project apart at a glance.
struct SessionRole: Codable, Equatable {
    var name: String
    var color: SessionRoleColor
}

enum SessionRoleColor: String, Codable, CaseIterable, Identifiable {
    case blue, green, orange, red, purple, pink, yellow, gray

    var id: String {
        rawValue
    }

    var color: Color {
        switch self {
        case .blue: .blue
        case .green: .green
        case .orange: .orange
        case .red: .red
        case .purple: .purple
        case .pink: .pink
        case .yellow: .yellow
        case .gray: .gray
        }
    }
}

@MainActor
@Observable
final class CockpitSessionRoles {
    static let shared = CockpitSessionRoles()
    static let key = "cockpit.sessions.roles"

    private(set) var roles: [SessionID: SessionRole] = [:]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        let stored = (defaults.data(forKey: Self.key))
            .flatMap { try? JSONDecoder().decode([String: SessionRole].self, from: $0) } ?? [:]
        roles = Dictionary(uniqueKeysWithValues: stored.compactMap { key, role in
            UUID(uuidString: key).map { (SessionID(rawValue: $0), role) }
        })
    }

    func role(for sessionID: SessionID) -> SessionRole? {
        roles[sessionID]
    }

    /// An empty name and grey colour remove the role.
    func set(_ role: SessionRole?, for sessionID: SessionID) {
        let trimmed = role.map { SessionRole(name: $0.name.trimmingCharacters(in: .whitespaces), color: $0.color) }
        roles[sessionID] = trimmed.flatMap { $0.name.isEmpty && $0.color == .gray ? nil : $0 }
        save()
    }

    /// Roles of sessions that left the workspace; a live tile keeps its role.
    @discardableResult
    func retain(sessions: Set<SessionID>) -> Int {
        let dropped = roles.keys.filter { !sessions.contains($0) }
        guard !dropped.isEmpty else { return 0 }
        for sessionID in dropped {
            roles[sessionID] = nil
        }
        save()
        return dropped.count
    }

    private func save() {
        let stored = Dictionary(uniqueKeysWithValues: roles.map { ($0.key.rawValue.uuidString, $0.value) })
        defaults.set(try? JSONEncoder().encode(stored), forKey: Self.key)
    }
}

/// The colour dot and role name next to a session's title.
struct SessionRoleBadge: View {
    let sessionID: SessionID
    private var roles = CockpitSessionRoles.shared

    init(sessionID: SessionID) {
        self.sessionID = sessionID
    }

    var body: some View {
        if let role = roles.role(for: sessionID) {
            HStack(spacing: 4) {
                Circle().fill(role.color.color).frame(width: 8, height: 8)
                if !role.name.isEmpty {
                    Text(role.name).font(.caption2.weight(.semibold)).foregroundStyle(role.color.color)
                }
            }
            .help(role.name.isEmpty ? String(localized: "Sessionfarbe", bundle: .main) : role.name)
            .accessibilityLabel(String(localized: "Rolle \(role.name)", bundle: .main))
        }
    }
}

/// Edits a session's role and colour inside the session menu.
struct SessionRoleEditor: View {
    let sessionID: SessionID
    @State private var name = ""
    @State private var color = SessionRoleColor.gray
    private var roles = CockpitSessionRoles.shared

    init(sessionID: SessionID) {
        self.sessionID = sessionID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(String(localized: "Rolle, z. B. Lead, Review, Tests", bundle: .main), text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack(spacing: 6) {
                ForEach(SessionRoleColor.allCases) { option in
                    Button { color = option; save() } label: {
                        Circle().fill(option.color).frame(width: 16, height: 16)
                            .overlay(Circle().stroke(.primary, lineWidth: color == option ? 2 : 0))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.rawValue)
                }
            }
        }
        .padding(.horizontal, 8)
        .onAppear {
            name = roles.role(for: sessionID)?.name ?? ""
            color = roles.role(for: sessionID)?.color ?? .gray
        }
        .onChange(of: name) { save() }
    }

    private func save() {
        roles.set(.init(name: name, color: color), for: sessionID)
    }
}
