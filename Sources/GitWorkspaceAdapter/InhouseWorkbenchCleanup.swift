import CockpitInboxFeature
import Foundation

/// Removes a finished worker's own inhouse-run workbenches on Inhouse (STO-20261118-A). It takes inhouse-run's
/// own lock (atomic mkdir, never a takeover), so no run syncs into the removal; ps, lsof and `.inhouse-keep`
/// or the janitor keep list keep a workbench. Other projects, other hosts and `ahoi-chromium.*` never match.
/// The removal itself is the installed janitor's `Remover` (#157): it writes the `DELETE`/`REMOVED` or
/// `FAILED` lines of the Inhouse ledger `~/inhouse/logs/cleanup-YYYYMM.log` with this path as the actor;
/// without a loadable janitor no workbench is removed.
public enum InhouseWorkbenchCleanup {
    /// Housekeeping retires the same finished worker every round: one SSH call per worktree while it runs,
    /// none once nothing of it is left, and a kept one again only after `retryInterval`.
    /// Nil when skipped for that reason.
    public static func retire(worktree: String) async -> InhouseWorkbenchRetirement.Report? {
        guard attempts.begin(worktree) else { return nil }
        let report = await run(worktree: worktree)
        attempts.end(worktree, settled: report.detail == nil && report.results.allSatisfy(\.removed))
        return report
    }

    /// A finished worker's workbench is a cache: its removal runs beside the local worktree retirement and never
    /// holds it up or fails it; `log` gets the summary unless the call was skipped.
    public static func retireInBackground(
        worktree: String?, branch: String?, repository: String, owners: Int,
        log: @escaping @Sendable (String) -> Void,
    ) {
        guard InhouseWorkbenchRetirement.eligible(
            worktree: worktree, branch: branch, repository: repository, owners: owners,
        ), let worktree else { return }
        Task.detached(priority: .utility) {
            if let report = await retire(worktree: worktree) {
                log(report.summary)
            }
        }
    }

    static let retryInterval: TimeInterval = 1800
    private static let attempts = Attempts()

    private final class Attempts: @unchecked Sendable {
        private let lock = NSLock()
        private var running: Set<String> = [], settled: Set<String> = [], last: [String: Date] = [:]

        func begin(_ worktree: String) -> Bool {
            lock.withLock {
                guard !running.contains(worktree), !settled.contains(worktree),
                      Date().timeIntervalSince(last[worktree] ?? .distantPast) >= retryInterval else { return false }
                running.insert(worktree); last[worktree] = Date()
                return true
            }
        }

        func end(_ worktree: String, settled done: Bool) {
            lock.withLock {
                running.remove(worktree)
                if done {
                    settled.insert(worktree)
                }
            }
        }
    }

    static func run(worktree: String) async -> InhouseWorkbenchRetirement.Report {
        // The user's Inhouse lock, as inhouse-run reads it (inhouse-run:260-271): no ssh, no cleanup.
        let userLock = ProcessInfo.processInfo.environment["INHOUSE_SPERRE"]
            ?? NSHomeDirectory() + "/.config/vossmedien/inhouse-gesperrt"
        guard !FileManager.default.fileExists(atPath: userLock) else {
            return .init(detail: "Inhouse vom Nutzer gesperrt; Werkbank bleibt")
        }
        let paths = Array(Set([worktree, URL(fileURLWithPath: worktree).resolvingSymlinksInPath().path]))
        guard let host = sourceHost(), let data = try? JSONSerialization.data(withJSONObject: [
            "sourceHost": host, "worktrees": paths.sorted(),
        ]) else { return .init(detail: "Herkunft dieses Macs nicht lesbar; Werkbank bleibt") }
        let remote = ["/usr/bin/python3", "-I", "-c", script, data.base64EncodedString()]
            .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        do {
            let result = try await TaskArtifactCleanupProcess.run("/usr/bin/ssh", [
                "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10",
                "build-host.local", remote,
            ], timeout: 600)
            guard result.status == 0 else { return .init(detail: "Inhouse nicht erreichbar; Werkbank bleibt") }
            return try JSONDecoder().decode(InhouseWorkbenchRetirement.Report.self, from: result.stdout)
        } catch {
            return .init(detail: "Inhouse-Aufruf unbestätigt; Werkbank bleibt")
        }
    }

    /// The `hostname -s` inhouse-run writes into `.inhouse-source`.
    static func sourceHost() -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0,
              let name = String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8),
              let short = name.split(separator: ".").first, !short.isEmpty else { return nil }
        return String(short)
    }

    static let script = core + #"""

    import base64, pwd, socket, sys
    try:
        request = json.loads(base64.b64decode(sys.argv[1], validate=True))
        if socket.gethostname().split('.')[0].lower() != 'macbookpro2026':
            raise OSError('Falscher Inhousehost; kein Effekt')
        print(json.dumps(wb_retire(pathlib.Path(pwd.getpwuid(os.getuid()).pw_dir),
                                   request['sourceHost'], request['worktrees'])))
    except Exception as error:
        print(json.dumps(dict(results=[], detail=str(error)[:1500])))
    """#
}

extension InhouseWorkbenchCleanup {
    /// Host-independent part; the tests run it against a fixture home.
    static let core = #"""
    import contextlib, fcntl, importlib.machinery, importlib.util, json, os, pathlib, shutil, stat, subprocess, sys
    import time

    WB_ACTOR = 'Terminal Cockpit worker retirement'

    def wb_janitor(home):
        """The installed janitor, whose Remover writes the ledger line of every removal (#157).

        An older janitor that prints its lines and writes the ledger only at the end of its own run
        would remove without a line here, so it counts as not loadable.
        """
        path = home / 'inhouse/toolchains/bin/inhouse-cleanup'
        if 'INHOUSE_LEDGER_ACTOR' not in path.read_text(encoding='utf-8', errors='replace'):
            raise OSError('Janitor ohne Ledger-Urheber (#157)')
        sys.dont_write_bytecode = True
        loader = importlib.machinery.SourceFileLoader('workbench_retirement_janitor', str(path))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        janitor = importlib.util.module_from_spec(spec)
        loader.exec_module(janitor)
        janitor.LOG_DIR = home / 'inhouse/logs'
        import inspect
        if not callable(getattr(janitor, 'write_ledger', None)) \
                or 'expected_identity' not in inspect.signature(janitor.Remover.path).parameters:
            raise OSError('Janitor ohne sofortiges Ledger oder Identitätsprüfung (#157)')
        return janitor

    def wb_run(argv, timeout=120):
        return subprocess.run(argv, capture_output=True, timeout=timeout)

    def wb_marker(entry):
        marker = entry / '.inhouse-source'
        s = marker.lstat()
        if not stat.S_ISREG(s.st_mode) or s.st_uid != os.getuid():
            return None
        with open(marker, 'rb') as stream:
            return stream.read(8192).decode('utf-8', 'replace').split('\n', 1)[0]

    def wb_keep_list(home):
        keep, path = set(), home / 'inhouse/config/cleanup-keep.txt'
        if path.exists():
            for raw in path.read_text().splitlines():
                line = raw.partition('#')[0].strip()
                if line:
                    keep.add(str(home) + line[1:] if line == '~' or line.startswith('~/') else os.path.expanduser(line))
        return keep

    def wb_guard(entry, keep, scan=None):
        p = str(entry)
        real_p = os.path.realpath(p) if os.path.exists(p) else p
        if os.path.lexists(entry / '.inhouse-keep'):
            return 'Keep-Marker .inhouse-keep'
        for k in keep:
            k = k.rstrip('/')
            if p == k or p.startswith(k + '/') or k.startswith(p + '/'):
                return 'Keep-Liste'
        if scan is None:
            scan = {}
        if 'ps' not in scan:
            try:
                ps = wb_run(['/bin/ps', '-axww', '-o', 'command='], 60)
                scan['ps'] = ps.stdout.decode('utf-8', 'replace').splitlines() if ps.returncode == 0 else None
            except Exception:
                scan['ps'] = None
        if scan['ps'] is None or any(p in line or real_p in line for line in scan['ps']):
            return 'Prozess nennt die Werkbank oder Prozessliste nicht lesbar'
        if 'cwds' not in scan:
            try:
                cwds = wb_run(['/usr/sbin/lsof', '-n', '-P', '-a', '-d', 'cwd', '-u', str(os.getuid()), '-Fn'], 60)
                cwd_errs = [l for l in cwds.stderr.decode('utf-8', 'replace').splitlines() if 'WARNING' not in l]
                if cwds.returncode in (0, 1) and not cwd_errs:
                    scan['cwds'] = [
                        (l[1:].rstrip('/'), (os.path.realpath(l[1:]) if os.path.exists(l[1:]) else l[1:]).rstrip('/'))
                        for l in cwds.stdout.decode('utf-8', 'replace').splitlines()
                        if l.startswith('n') and len(l) > 1
                    ]
                else:
                    scan['cwds'] = None
            except Exception:
                scan['cwds'] = None
        if scan['cwds'] is None:
            return 'offene Datei oder Arbeitsverzeichnis (lsof)'
        targets = (p.rstrip('/'), real_p.rstrip('/'))
        if any(c == t or c.startswith(t + '/') for cp, cr in scan['cwds'] for c in (cp, cr) for t in targets):
            return 'offene Datei oder Arbeitsverzeichnis (lsof)'
        try:
            handles = wb_run(['/usr/sbin/lsof', '-n', '-P', '-F', 'n', '+D', p], 120)
        except Exception:
            return 'offene Datei oder Arbeitsverzeichnis (lsof)'
        errors = [l for l in handles.stderr.decode('utf-8', 'replace').splitlines() if 'WARNING' not in l]
        if handles.returncode not in (0, 1) or handles.stdout or errors:
            return 'offene Datei oder Arbeitsverzeichnis (lsof)'
        return None

    def wb_remove(entry, lock, keep, wanted, janitor, source_host, scan=None):
        name = entry.name
        try:
            lock.parent.mkdir(parents=True, exist_ok=True)
            os.mkdir(lock)
        except OSError:
            return dict(name=name, removed=False, detail='inhouse-run-Sperre aktiv')
        mine = None
        try:
            mine = 'terminal-cockpit worker retirement %d %d\n' % (os.getpid(), int(time.time()))
            (lock / 'owner').write_text(mine)
            before = entry.lstat()
            reason = wb_guard(entry, keep, scan)
            if reason:
                return dict(name=name, removed=False, detail=reason)
            now = entry.lstat()
            if (now.st_dev, now.st_ino) != (before.st_dev, before.st_ino) or wb_marker(entry) not in wanted:
                return dict(name=name, removed=False, detail='Werkbank während der Prüfung geändert')
            os.environ['INHOUSE_LEDGER_ACTOR'] = '%s (%s, pid %d)' % (WB_ACTOR, source_host, os.getpid())
            # The janitor prints its ledger lines; stdout carries only this script's JSON.
            remover = janitor.Remover(True)
            with contextlib.redirect_stdout(sys.stderr):
                removed = remover.path(entry, 'finished worker workbench', (now.st_dev, now.st_ino, now.st_mode))
                # A path that failed even as root stays parked until it changes, as in the janitor's own run;
                # saved under the janitor's run lock, and never at the cost of the reported outcome.
                if str(entry) in remover.parked:
                    try:
                        with open(janitor.LOG_DIR / '.cleanup.lock', 'a') as run_lock:
                            fcntl.flock(run_lock, fcntl.LOCK_EX)
                            remover.save_parked()
                    except OSError:
                        pass
            if not removed:
                return dict(name=name, removed=False, detail='Entfernen nicht bestätigt; Grund im Inhouse-Ledger')
            if os.path.lexists(entry):
                return dict(name=name, removed=False, detail='nach Entfernen weiterhin vorhanden')
            return dict(name=name, removed=True, detail='entfernt')
        finally:
            # Release only a lock that is still ours; a manual unlock may have handed it to a new run.
            try:
                if (lock / 'owner').read_text() == mine:
                    shutil.rmtree(lock, ignore_errors=True)
            except OSError:
                pass

    def wb_retire(home, source_host, worktrees):
        if not source_host or ':' in source_host or '\n' in source_host \
                or any(not w.startswith('/') or '\n' in w for w in worktrees):
            raise OSError('Ungültige Herkunft; kein Effekt')
        builds = home / 'inhouse/builds'
        if not builds.is_dir() or os.path.realpath(builds) != str(builds):
            return dict(results=[], detail='kein Werkbankordner')
        wanted, keep, results, scan = {source_host + ':' + w for w in worktrees}, wb_keep_list(home), [], {}
        janitor = None
        for entry in sorted(builds.iterdir()):
            if entry.name.startswith('.') or entry.name.startswith('ahoi-chromium.'):
                continue
            try:
                s = entry.lstat()
                if not stat.S_ISDIR(s.st_mode) or s.st_uid != os.getuid() or wb_marker(entry) not in wanted:
                    continue
            except OSError:
                continue
            if janitor is None:
                try:
                    janitor = wb_janitor(home)
                except Exception as error:
                    return dict(results=results, detail='Janitor nicht ladbar, keine Löschung ohne Ledger: '
                                + str(error)[:300])
            results.append(wb_remove(entry, home / 'inhouse/locks' / ('build-' + entry.name), keep, wanted,
                                     janitor, source_host, scan))
        free = os.statvfs(builds)
        return dict(results=results, freeBytes=free.f_bavail * free.f_frsize)
    """#
}
