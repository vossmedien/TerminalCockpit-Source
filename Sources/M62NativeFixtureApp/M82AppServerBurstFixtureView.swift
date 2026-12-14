import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation
import SwiftUI

struct M82AppServerBurstFixtureView: View {
    @State private var state = M82BurstState.idle

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("App-Server-Transport")
                .font(.largeTitle.bold())
            Text("Nativer E2E-Test mit dem produktiven JSON-RPC-Reader")
                .foregroundStyle(.secondary)
            GroupBox("Status") {
                VStack(alignment: .leading, spacing: 8) {
                    Label(state.title, systemImage: state.systemImage)
                        .font(.headline)
                    Text(state.detail)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Transportergebnis: \(state.detail)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
            Button("64 JSON-RPC-Anfragen senden") {
                guard state != .running else { return }
                state = .running
                Task { state = await M82BurstRunner.run() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(state == .running)
            .accessibilityHint(
                "Sendet 64 parallele Anfragen durch den produktiven, reihenfolgegesicherten App-Server-Reader.",
            )
        }
        .padding(32)
        .frame(minWidth: 620, minHeight: 360, alignment: .topLeading)
    }
}

private enum M82BurstState: Equatable {
    case idle
    case running
    case passed
    case failed(String)

    var title: String {
        switch self {
        case .idle: "Bereit"
        case .running: "64 Anfragen laufen …"
        case .passed: "64 von 64 geordnet beantwortet"
        case .failed: "Transportfehler"
        }
    }

    var detail: String {
        switch self {
        case .idle: "Noch kein Lauf gestartet."
        case .running: "Frames werden über eine echte Pipe gelesen und als JSON-RPC dekodiert."
        case .passed:
            "Alle Antworten kamen vollständig und geordnet an; " +
                "ein unerwarteter Exit 73 wurde eindeutig zugeordnet."
        case let .failed(message): message
        }
    }

    var systemImage: String {
        switch self {
        case .idle: "circle"
        case .running: "arrow.trianglehead.2.clockwise.rotate.90"
        case .passed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
}

private enum M82BurstRunner {
    static func run() async -> M82BurstState {
        let fixture: M82BurstFixture
        do {
            fixture = try M82BurstFixture()
        } catch {
            return .failed("Fixture konnte nicht vorbereitet werden: \(error.localizedDescription)")
        }

        var client: CodexAppServerClient?
        do {
            let connected = try await CodexAppServerClient.connect(
                executableURL: fixture.executable,
                profile: fixture.profile,
                clientInfo: AppServerClientInfo(name: "native-m82-burst", version: "1"),
            )
            client = connected
            let ordinals = try await requestOrdinals(from: connected)
            guard ordinals.count == 64, Set(ordinals) == Set(2 ... 65) else {
                throw M82BurstError.incompleteResult
            }
            _ = await connected.stop()
            client = nil
            fixture.remove()
            try await verifyUnexpectedExitStatus()
            return .passed
        } catch {
            if let client {
                _ = await client.stop()
            }
            fixture.remove()
            return .failed(error.localizedDescription)
        }
    }

    private static func requestOrdinals(from client: CodexAppServerClient) async throws -> [Int] {
        try await withThrowingTaskGroup(of: Int.self) { group in
            for requestIndex in 0 ..< 64 {
                group.addTask {
                    let result: JSONValue = try await client.request(
                        method: "burst/\(requestIndex)",
                        as: JSONValue.self,
                        timeout: .seconds(15),
                    )
                    guard case let .object(values) = result,
                          case let .number(ordinal)? = values["ordinal"]
                    else {
                        throw M82BurstError.invalidResult
                    }
                    return Int(ordinal)
                }
            }
            var values: [Int] = []
            for try await value in group {
                values.append(value)
            }
            return values
        }
    }

    private static func verifyUnexpectedExitStatus() async throws {
        let fixture = try M82UnexpectedExitFixture()
        defer { fixture.remove() }
        let client = try await CodexAppServerClient.connect(
            executableURL: fixture.executable,
            profile: fixture.profile,
            clientInfo: AppServerClientInfo(name: "native-m82-exit", version: "1"),
        )

        do {
            let _: JSONValue = try await client.request(
                method: "thread/list",
                as: JSONValue.self,
                timeout: .seconds(5),
            )
            _ = await client.stop()
            throw M82BurstError.unexpectedExitRequestSucceeded
        } catch let error as CodexAppServerError {
            _ = await client.stop()
            guard error == .transportClosed(73) else {
                throw M82BurstError.unexpectedExitStatus(error)
            }
        }
    }
}
