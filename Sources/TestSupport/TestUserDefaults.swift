import Foundation

/// Volatile preference suites for tests and labs.
///
/// A suite created here is registered and removed again: `removePersistentDomain` plus deletion
/// of the plist file at process exit, and a bounded cleanup process that deletes the registered
/// plists after the test process ended. The second step is required because `cfprefsd` writes an
/// empty plist for a removed domain while the process exits; deleting the file inside the process
/// would be undone by that flush. A failed test or an aborted process therefore leaves no suite in
/// `~/Library/Preferences` either.
///
/// Only names that this helper created are ever removed. A name has the fixed prefix `tc-tests-`, a
/// sanitized purpose and a UUID; every other name – the app or companion bundle ID, a `group.…`
/// suite, a path segment such as `../x`, or any foreign domain – is rejected before a domain or a
/// file is touched. `Scripts/check-test-suiten.sh` rejects direct `UserDefaults(suiteName:)` calls
/// outside this file.
public enum TestUserDefaults {
    /// Fixed prefix of every suite name this helper creates. A name without it is never accepted.
    public static let prefix = "tc-tests-"

    /// Returns the volatile suite `name` and registers it for removal.
    ///
    /// - Precondition: `name` was created by this helper (`freshName(_:)`/`volatile(_:)`) or at
    ///   least carries its fixed prefix plus UUID. An accepted foreign domain would be deleted at
    ///   process end, so anything else aborts the test instead of touching the file.
    public static func suite(_ name: String) -> UserDefaults? {
        guard register(name) else {
            preconditionFailure("""
            TestUserDefaults rejected "\(name)". Suite names are created by this helper \
            (`\(prefix)<purpose>-<UUID>`); the app and companion bundle IDs, `group.` suites, \
            paths and foreign domains are never deleted.
            """)
        }
        return UserDefaults(suiteName: name)
    }

    /// Creates a fresh volatile suite named `<prefix><purpose>-<UUID>`.
    public static func volatile(_ purpose: String = "suite") -> UserDefaults? {
        suite(freshName(purpose))
    }

    /// Returns the volatile suite `name`; aborts the test when Foundation refuses the name.
    ///
    /// Use this in a stored property or a non-throwing fixture. There is deliberately no fallback
    /// to `.standard`: a test that cannot get its own suite must fail instead of writing into the
    /// preferences of the running app.
    public static func store(_ name: String) -> UserDefaults {
        guard let defaults = suite(name) else {
            preconditionFailure("Foundation refused the volatile suite \"\(name)\".")
        }
        return defaults
    }

    /// Returns a fresh name `<prefix><purpose>-<UUID>` that `suite`, `register` and `remove` accept.
    ///
    /// The purpose is reduced to letters, digits, `.`, `-` and `_`; `..` collapses to `-`. A path
    /// separator, a traversal or a bundle ID in a purpose therefore becomes a harmless part of a
    /// suite name below `tc-tests-`.
    public static func freshName(_ purpose: String = "suite") -> String {
        let sanitized = String(purpose.map { character in
            character.isLetter || character.isNumber || character == "." || character == "-" || character == "_"
                ? character
                : "-"
        })
        var stem = sanitized.isEmpty ? "suite" : sanitized
        while stem.contains("..") {
            stem = stem.replacingOccurrences(of: "..", with: "-")
        }
        return "\(prefix)\(stem)-\(UUID().uuidString)"
    }

    /// Registers a suite name whose domain is removed when the process ends.
    ///
    /// Returns `false` and touches nothing for a name this helper did not create.
    @discardableResult
    public static func register(_ name: String) -> Bool {
        guard isGeneratedName(name) else { return false }
        registry.lock.withLock {
            guard !registry.names.contains(name) else { return }
            registry.names.append(name)
            recordLocked(name)
        }
        return true
    }

    /// Removes a suite this process registered: persisted domain, cache and plist file.
    ///
    /// Returns `false` and touches nothing for any other name, including a well-formed name that
    /// this process never created and every foreign domain.
    @discardableResult
    public static func remove(_ name: String) -> Bool {
        let registered = registry.lock.withLock { registry.names.contains(name) }
        guard registered, isGeneratedName(name) else { return false }
        // `UserDefaults(suiteName:)` würde die Domain erneut anlegen; `.standard` entfernt sie nur.
        UserDefaults.standard.removePersistentDomain(forName: name)
        guard let preferences = preferencesDirectory else { return true }
        try? FileManager.default.removeItem(at: preferences.appending(path: "\(name).plist"))
        return true
    }

    /// Removes every suite this process created. Runs once at process exit.
    public static func removeAll() {
        let names = registry.lock.withLock { registry.names }
        for name in names {
            remove(name)
        }
    }

    /// Whether `name` is exactly `<prefix><stem>-<UUID>` with a safe stem.
    ///
    /// The prefix excludes the app, companion and extension bundle IDs as well as every `group.…`
    /// suite by construction; the stem check additionally excludes path separators and `..` so a
    /// name can never point outside `~/Library/Preferences`.
    public static func isGeneratedName(_ name: String) -> Bool {
        guard name.hasPrefix(prefix), !name.contains("/"), !name.contains("..") else { return false }
        let rest = name.dropFirst(prefix.count) // "<stem>-<UUID>"
        guard rest.count > 37 else { return false }
        let uuidPart = rest.suffix(36)
        guard UUID(uuidString: String(uuidPart)) != nil else { return false }
        let stemPart = rest.dropLast(36)
        guard stemPart.hasSuffix("-") else { return false }
        let stem = stemPart.dropLast()
        guard !stem.isEmpty else { return false }
        return stem.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
    }

    private static var preferencesDirectory: URL? {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appending(path: "Preferences", directoryHint: .isDirectory)
    }

    private static let registry = Registry()

    /// Appends the name to the cleanup list and starts the exit handler and the cleanup process.
    private static func recordLocked(_ name: String) {
        if registry.cleanupList == nil {
            let list = FileManager.default.temporaryDirectory
                .appending(path: "tc-test-defaults-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
            FileManager.default.createFile(
                atPath: list.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600],
            )
            registry.cleanupList = list
            startCleanupProcessLocked(list: list)
        }
        if let list = registry.cleanupList, let handle = try? FileHandle(forWritingTo: list) {
            handle.seekToEndOfFile()
            handle.write(Data("\(name)\n".utf8))
            try? handle.close()
        }
        guard !registry.exitHandlerInstalled else { return }
        registry.exitHandlerInstalled = true
        atexit(removeRegisteredTestUserDefaultSuites)
    }

    /// Waits for this process to end and deletes the registered plists afterwards.
    ///
    /// The cleanup runs as a plain child in the caller's process group: an aborted or killed test
    /// run takes it down instead of leaving a detached shell behind. It touches no file while the
    /// test process is alive — the suites are in use — and deletes only after its end, so the empty
    /// plists that `cfprefsd` writes during the exit are removed as well. The wait runs in rounds of
    /// at most one hour; a round that ends while the process is still alive hands the manifest to the
    /// next round, so a long test process keeps its post-exit cleanup. Standard input, output and
    /// error go to `/dev/null`; an inherited pipe would keep the harness waiting for EOF until the
    /// cleanup process ends.
    private static func startCleanupProcessLocked(list: URL) {
        let identifier = ProcessInfo.processInfo.processIdentifier
        let preferences = preferencesDirectory?.path ?? "\(NSHomeDirectory())/Library/Preferences"
        let script = """
        deadline=$((SECONDS + 3600))
        while kill -0 \(identifier) 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do sleep 1; done
        # Lebt der Testprozess nach einer Stunde noch, wird nichts gelöscht: seine Suiten sind in
        # Gebrauch. Das Manifest bleibt erhalten, und eine neue, ebenfalls auf eine Stunde
        # begrenzte Wachrunde übernimmt den Nachlauf nach dem Prozessende.
        if kill -0 \(identifier) 2>/dev/null; then
            if [ -n "${TC_SUITE_CLEANUP_SCRIPT:-}" ]; then exec /bin/sh -c "$TC_SUITE_CLEANUP_SCRIPT"; fi
            exit 0
        fi
        attempt=0
        quiet=0
        while [ "$attempt" -lt 120 ]; do
            sleep 1
            found=0
            if [ -f "\(list.path)" ]; then
                while IFS= read -r name; do
                    if [ -n "$name" ] && [ -f "\(preferences)/$name.plist" ]; then
                        rm -f "\(preferences)/$name.plist"
                        found=1
                    fi
                done < "\(list.path)"
            fi
            attempt=$((attempt + 1))
            if [ "$attempt" -ge 30 ] && [ "$found" -eq 0 ]; then
                quiet=$((quiet + 1))
            else
                quiet=0
            fi
            if [ "$attempt" -ge 30 ] && [ "$quiet" -ge 3 ]; then break; fi
        done
        rm -f "\(list.path)"
        """
        runCleanupShell(script)
    }

    /// Starts `/bin/sh -c <script>` through the same spawn path as the plist cleanup.
    ///
    /// Production use is the cleanup process. The regression test uses it to prove that the child
    /// inherits no descriptor of the test process.
    public static func runCleanupShell(_ script: String) {
        spawnCleanup(script)
    }

    /// Starts `/bin/sh -c <script>` in this process group with standard streams on `/dev/null`.
    ///
    /// Only the three standard streams exist in the child: every other descriptor is closed before
    /// `exec`. The cleanup process lives until the test process ends, in rounds of at most one hour,
    /// and an inherited pipe end of another concurrently running test would keep that test's output
    /// open until then — it would block while reading to EOF (5.11.2026: `ClaudeAPIKeychainTests` hung
    /// for hours in `readDataOfLength:` for exactly this reason).
    private static func spawnCleanup(_ script: String) {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else { return }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { return }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        for descriptor in Int32(0) ... 2 {
            posix_spawn_file_actions_addopen(&fileActions, descriptor, "/dev/null", O_RDWR, 0)
        }

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        // Die nächste Wachrunde startet denselben Text über diese Variable, ohne eine zweite Datei.
        environment["TC_SUITE_CLEANUP_SCRIPT"] = script
        let arguments = ["/bin/sh", "-c", script].map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in arguments {
                free(pointer)
            }
            for pointer in variables {
                free(pointer)
            }
        }
        var spawnIdentifier: pid_t = 0
        _ = posix_spawn(&spawnIdentifier, "/bin/sh", &fileActions, &attributes, arguments, variables)
    }
}

private func removeRegisteredTestUserDefaultSuites() {
    TestUserDefaults.removeAll()
}

private final class Registry: @unchecked Sendable {
    let lock = NSLock()
    var names: [String] = []
    var cleanupList: URL?
    var exitHandlerInstalled = false
}
