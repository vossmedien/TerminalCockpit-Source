import CodexAppServerClient
import CodexRuntime
import Foundation

enum M82BurstError: LocalizedError {
    case invalidResult
    case incompleteResult
    case unexpectedExitRequestSucceeded
    case unexpectedExitStatus(CodexAppServerError)

    var errorDescription: String? {
        switch self {
        case .invalidResult: "Eine Antwort hatte nicht das erwartete JSON-RPC-Format."
        case .incompleteResult: "Nicht alle 64 Antworten kamen eindeutig und vollständig an."
        case .unexpectedExitRequestSucceeded: "Eine Anfrage überlebte den unerwarteten App-Server-Exit."
        case let .unexpectedExitStatus(error): "Exit 73 wurde nicht eindeutig zugeordnet: \(error.localizedDescription)"
        }
    }
}

struct M82BurstFixture {
    let root: URL
    let executable: URL
    let profile: CodexRuntimeProfile

    init() throws {
        root = CodexRuntimePaths.canonicalTemporaryDirectory()
            .appending(path: "terminal-cockpit-native-m82-\(UUID().uuidString)", directoryHint: .isDirectory)
        executable = root.appending(path: "fake-codex")
        profile = CodexRuntimeProfile(
            homeDirectory: root.appending(path: "home", directoryHint: .isDirectory),
            sqliteDirectory: root.appending(path: "sqlite", directoryHint: .isDirectory),
            logDirectory: root.appending(path: "logs", directoryHint: .isDirectory),
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = """
        #!/bin/zsh
        IFS= read -r initialize
        response='{"jsonrpc":"2.0","id":1,"result":'
        response+='{"userAgent":"x","codexHome":"x","platformFamily":"x","platformOs":"x"}}'
        print -r -- "$response"
        IFS= read -r initialized
        integer next_id=2
        while IFS= read -r pending; do
            /usr/bin/printf '{"jsonrpc":"2.0","id":%d,"result":{"ordinal":%d}}\\n' \
                "$next_id" "$next_id"
            (( next_id += 1 ))
        done
        """
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

struct M82UnexpectedExitFixture {
    let root: URL
    let executable: URL
    let profile: CodexRuntimeProfile

    init() throws {
        root = CodexRuntimePaths.canonicalTemporaryDirectory()
            .appending(path: "terminal-cockpit-native-m82-exit-\(UUID().uuidString)", directoryHint: .isDirectory)
        executable = root.appending(path: "fake-codex")
        profile = CodexRuntimeProfile(
            homeDirectory: root.appending(path: "home", directoryHint: .isDirectory),
            sqliteDirectory: root.appending(path: "sqlite", directoryHint: .isDirectory),
            logDirectory: root.appending(path: "logs", directoryHint: .isDirectory),
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = """
        #!/bin/zsh
        IFS= read -r initialize
        response='{"jsonrpc":"2.0","id":1,"result":'
        response+='{"userAgent":"x","codexHome":"x","platformFamily":"x","platformOs":"x"}}'
        print -r -- "$response"
        IFS= read -r initialized
        IFS= read -r pending
        exit 73
        """
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
