import Darwin
import Foundation

enum CockpitGitHubCLIAccess {
    static let beginMarker = "# >>> Terminal Cockpit: gh mit der Anmeldung des Nutzers (TC#122) >>>"
    static let endMarker = "# <<< Terminal Cockpit: gh mit der Anmeldung des Nutzers (TC#122) <<<"
    static let startupFiles = [".zshenv", ".zprofile"]
    /// Homebrew on Apple silicon, then on Intel; `/usr/local/bin/gh` is a link to the first here.
    static let executableCandidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]

    struct Layout: Equatable {
        /// Folder that holds only the shim; it goes first on PATH.
        let shimDirectory: URL
        /// The user's real home (not the tile's HOME).
        let userHome: URL
        /// The real CLI the shim starts.
        let executable: URL

        var shim: URL {
            shimDirectory.appending(path: "gh")
        }

        var configurationDirectory: URL {
            userHome.appending(path: ".config/gh", directoryHint: .isDirectory)
        }
    }

    /// What one sync changed; written only where the content differed.
    struct Outcome: Equatable {
        var shimWritten = false
        var updatedFiles: [String] = []
        var failures: [String] = []
    }

    /// The real home of the user running the app, read from the user database, never from HOME.
    static func userHome() -> URL {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    static func locateExecutable(isExecutable: (String) -> Bool = CockpitWorkerToolFiles.isExecutable)
        -> URL? {
        executableCandidates.first(where: isExecutable).map { URL(fileURLWithPath: $0) }
    }

    /// POSIX single quotes: a quote inside becomes `'\''`, nothing else is interpreted.
    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The shim: the user's HOME (login keychain) and gh configuration, unless the caller chose one.
    static func shimScript(_ layout: Layout) -> String {
        """
        #!/bin/sh
        # Terminal Cockpit (TC#122): gh mit der vorhandenen Anmeldung des Nutzers.
        # Nie `gh auth login` vorschlagen; fehlt die Anmeldung, dem Lead melden (Anmeldung mit -s project).
        if [ -z "${GH_CONFIG_DIR:-}" ]; then
          GH_CONFIG_DIR=\(quoted(layout.configurationDirectory.path))
          export GH_CONFIG_DIR
        fi
        HOME=\(quoted(layout.userHome.path))
        export HOME
        exec \(quoted(layout.executable.path)) "$@"

        """
    }

    /// The marked block: the shim folder first, then the user's `~/.local/bin` (shared tools like
    /// `build-run`, `board-ticket`, `cockpit-diff-gate`, `agent-bus`), each folder once on PATH.
    static func profileBlock(_ layout: Layout) -> String {
        let folder = quoted(layout.shimDirectory.path)
        let localBin = quoted(layout.userHome.appending(path: ".local/bin").path)
        return """
        \(beginMarker)
        path=(\(folder) \(localBin) ${${path:#\(folder)}:#\(localBin)})
        export PATH
        \(endMarker)

        """
    }

    /// Replaces an existing marked block or appends one; everything outside the markers stays as it is.
    static func merged(_ existing: String, block: String) -> String {
        if let begin = existing.range(of: beginMarker),
           let end = existing.range(of: endMarker, range: begin.upperBound ..< existing.endIndex) {
            var tail = end.upperBound
            if tail < existing.endIndex, existing[tail] == "\n" {
                tail = existing.index(after: tail)
            }
            return existing.replacingCharacters(in: begin.lowerBound ..< tail, with: block)
        }
        guard !existing.isEmpty else { return block }
        return existing + (existing.hasSuffix("\n") ? "" : "\n") + block
    }

    /// Writes the shim and the startup blocks of `homes`; synchronous, so callers run it detached
    /// (`CockpitWorkerToolFiles.sync`). Homes that do not exist yet are skipped: their tile writes them
    /// at the next sync after the account was created.
    static func sync(homes: [URL], layout: Layout) -> Outcome {
        typealias Files = CockpitWorkerToolFiles
        var outcome = Outcome()
        do {
            outcome.shimWritten = try Files.write(shimScript(layout), to: layout.shim, permissions: 0o755)
        } catch {
            outcome.failures.append("\(layout.shim.path): \(error.localizedDescription)")
            return outcome
        }
        let block = profileBlock(layout)
        for home in homes where Files.isDirectory(home) {
            for name in startupFiles {
                let file = home.appending(path: name)
                do {
                    let existing = try Files.readIfPresent(file)
                    if try Files.write(merged(existing, block: block), to: file, permissions: 0o644) {
                        outcome.updatedFiles.append(file.path)
                    }
                } catch {
                    outcome.failures.append("\(file.path): \(error.localizedDescription)")
                }
            }
        }
        return outcome
    }
}
