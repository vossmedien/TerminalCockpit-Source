import SwiftUI

/// Shared native access form. System work is injected by each app and never runs in the view.
public struct VoiceCredentialSettings: View {
    @Binding private var isConfigured: Bool
    private let available: @MainActor () async throws -> Bool
    private let save: @MainActor (String) async throws -> Bool
    private let remove: (@MainActor () async throws -> Bool)?
    @State private var key = ""
    @State private var editing = false
    @State private var busy = false
    @State private var error: String?
    @State private var operation: Task<Void, Never>?

    private enum Action { case check, save, remove }

    public init(
        isConfigured: Binding<Bool>, available: @escaping @MainActor () async throws -> Bool,
        save: @escaping @MainActor (String) async throws -> Bool,
        remove: (@MainActor () async throws -> Bool)? = nil,
    ) {
        _isConfigured = isConfigured
        self.available = available
        self.save = save
        self.remove = remove
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("OpenAI-Zugang für dieses Gerät").font(.headline)
            if !isConfigured || editing {
                SecureField("API-Schlüssel", text: $key).textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled().disabled(busy)
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
                Button("Im Schlüsselbund speichern") { run(.save) }
                    .disabled(key.isEmpty || busy)
            } else {
                Label("Schlüssel hinterlegt", systemImage: "key.fill").font(.caption)
            }
            if busy {
                ProgressView("Schlüsselbund wird geprüft …").font(.caption)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("voice.credential-error")
            }
            VStack(alignment: .leading, spacing: 8) {
                Button("Zugang erneut prüfen") { run(.check) }.disabled(busy)
                if isConfigured {
                    Button(editing ? "Zugang unverändert lassen" : "OpenAI-Zugang ändern") {
                        key = ""
                        editing.toggle()
                    }.disabled(busy)
                    if remove != nil {
                        Button("Schlüssel entfernen", role: .destructive) { run(.remove) }.disabled(busy)
                    }
                }
            }.font(.caption)
            if !isConfigured || editing {
                Text("Der Schlüssel bleibt auf diesem Gerät. Er wird nicht über iCloud übertragen.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { run(.check) }
        .onDisappear {
            operation?.cancel()
            key = ""
        }
    }

    private func run(_ action: Action) {
        guard !busy else { return }
        busy = true
        error = nil
        let value = key
        if action == .save {
            key = ""
        }
        operation = Task {
            defer { busy = false }
            do {
                let configured: Bool
                switch action {
                case .check: configured = try await available()
                case .save:
                    let saved = try await save(value)
                    try Task.checkCancellation()
                    guard saved else {
                        error = "Der API-Schlüssel hat kein gültiges Format."
                        return
                    }
                    configured = true
                case .remove:
                    guard try await remove?() == true else { throw VoiceConversationFailure.credentialUnavailable }
                    configured = false
                }
                try Task.checkCancellation()
                isConfigured = configured
                editing = false
            } catch is CancellationError {
                // Closing the form must not adopt a late result or start another operation.
            } catch {
                guard !Task.isCancelled else { return }
                let prefix = action == .save ? "Speichern nicht bestätigt. "
                    : action == .remove ? "Entfernen nicht bestätigt. " : ""
                self.error = prefix + error.localizedDescription
            }
        }
    }
}
