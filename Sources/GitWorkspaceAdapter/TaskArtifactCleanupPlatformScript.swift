import Foundation

/// Exact-object probes shared by the local Git guard and the BuildHost janitor adapter.
enum TaskArtifactCleanupPlatformScript {
    static let source = #"""
    import base64, hashlib, json, os, pathlib, plistlib, stat, subprocess, sys
    request = json.loads(base64.b64decode(sys.argv[1], validate=True))
    m, a, action = request['manifest'], request['artifact'], request['action']
    p = pathlib.Path(a['path'])
    mutating = False

    def run(argv, timeout=45):
        return subprocess.run(argv, capture_output=True, timeout=timeout)

    def filesystem(path):
        output = run(['/bin/df', '-Pk', str(path)])
        if output.returncode:
            raise OSError('Dateisystemmessung fehlgeschlagen')
        row = output.stdout.decode().splitlines()[-1].split()
        disk = run(['/usr/sbin/diskutil', 'info', '-plist', row[0]])
        if disk.returncode:
            raise OSError('Volumeidentität nicht lesbar')
        volume = plistlib.loads(disk.stdout)['VolumeUUID'].upper()
        return volume, int(row[3]) * 1024

    def identity(path):
        s = path.lstat()
        volume, free = filesystem(path.parent)
        return dict(device=s.st_dev, inode=s.st_ino, mode=s.st_mode, uid=s.st_uid,
                    birthtime=repr(s.st_birthtime), realPath=os.path.realpath(path), volumeUUID=volume)

    def absent(path, expected):
        volume, free = filesystem(path.parent)
        if volume != expected['volumeUUID'].upper() \
                or os.path.realpath(path.parent) != str(pathlib.Path(expected['realPath']).parent):
            raise OSError('Volume oder Elternbindung geändert; Absenz nicht bewiesen')
        try:
            path.lstat()
        except FileNotFoundError:
            return True
        return False

    def require_identity(path, expected):
        if identity(path) != expected or expected['uid'] != os.getuid():
            raise OSError('Objektidentität geändert; ursprünglicher Owner muss zuordnen')
        if stat.S_ISLNK(expected['mode']):
            raise OSError('Symlink ist kein freigegebenes Cleanupobjekt')

    def digest(path):
        fd = os.open(str(path), os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, 'rb') as stream:
            s = os.fstat(stream.fileno())
            if not stat.S_ISREG(s.st_mode):
                raise OSError('Hashquelle ist keine reguläre Datei')
            h = hashlib.sha256()
            for block in iter(lambda: stream.read(1024 * 1024), b''):
                h.update(block)
            after = os.fstat(stream.fileno())
            fields = ('st_dev', 'st_ino', 'st_mode', 'st_uid', 'st_size', 'st_mtime_ns', 'st_ctime_ns')
            if any(getattr(s, key) != getattr(after, key) for key in fields):
                raise OSError('Hashquelle während Lesung geändert')
            return h.hexdigest()

    def handoffs():
        for item in a['handoffs']:
            target = pathlib.Path(item['destination'])
            s = target.lstat()
            if os.path.realpath(target) != str(target) or s.st_uid != os.getuid() \
                    or s.st_mode & 0o077 or target.parent.stat().st_mode & 0o077:
                raise OSError('Originaldatenübergabe ist nicht privat geschützt')
            if digest(target) != item['sha256']:
                raise OSError('Originaldatenübergabe fehlt oder Hash stimmt nicht')

    def tree_guard():
        if not stat.S_ISDIR(p.lstat().st_mode):
            raise OSError('Erwartetes Verzeichnis fehlt')
        device = p.lstat().st_dev
        for root, dirs, files in os.walk(p, followlinks=False, onerror=lambda error: (_ for _ in ()).throw(error)):
            if '.buildHost-keep' in dirs or '.buildHost-keep' in files:
                raise OSError('Gültiger Keepmarker; Owner muss konkrete Abhängigkeit klären')
            for name in dirs:
                s = (pathlib.Path(root) / name).lstat()
                if not stat.S_ISLNK(s.st_mode) and s.st_dev != device:
                    raise OSError('Untergeordnetes Dateisystem geschützt')

    def local_probe():
        require_identity(pathlib.Path(m['repository']), m['repositoryIdentity'])
        if absent(p, a['identity']):
            volume, free = filesystem(p.parent)
            return dict(present=False, volumeUUID=volume, freeBytes=free)
        require_identity(p, a['identity'])
        handoffs()
        tree_guard()
        cwds = run(['/usr/sbin/lsof', '-n', '-P', '-a', '-d', 'cwd', '-u', str(os.getuid()), '-Fn'], 30)
        cwd_errors = [l for l in cwds.stderr.decode('utf-8', 'replace').splitlines() if 'WARNING' not in l]
        if cwds.returncode not in (0, 1) or cwd_errors:
            raise OSError('Prozess-/CWD-/Handlegrenze offen; vorhandene Referenzen zuerst freigeben')
        target_abs = str(p).rstrip('/')
        target_real = os.path.realpath(p).rstrip('/')
        for line in cwds.stdout.decode('utf-8', 'replace').splitlines():
            if not line.startswith('n') or len(line) <= 1:
                continue
            cwd = line[1:].rstrip('/')
            cwd_real = (os.path.realpath(cwd) if os.path.exists(cwd) else cwd).rstrip('/')
            if any(c == t or c.startswith(t + '/') for c in (cwd, cwd_real) for t in (target_abs, target_real)):
                raise OSError('Prozess-/CWD-/Handlegrenze offen; vorhandene Referenzen zuerst freigeben')
        handles = run(['/usr/sbin/lsof', '-n', '-P', '-F', 'n', '+D', str(p)], 60)
        handle_errors = [l for l in handles.stderr.decode('utf-8', 'replace').splitlines() if 'WARNING' not in l]
        if handles.returncode not in (0, 1) or handle_errors or handles.stdout:
            raise OSError('Prozess-/CWD-/Handlegrenze offen; vorhandene Referenzen zuerst freigeben')
        volume, free = filesystem(p.parent)
        return dict(present=True, volumeUUID=volume, freeBytes=free)

    def delivery():
        import zipfile
        d = m['delivery']
        require_identity(pathlib.Path(m['repository']), m['repositoryIdentity'])
        if digest(pathlib.Path(d['deliveredPath'])) != d['sha256']:
            raise OSError('Tatsächliche Lieferung fehlt oder wurde geändert')
        if d['kind'] == 'exportedFile':
            return dict(present=True)
        manifest = pathlib.Path(d['manifestPath'])
        if digest(manifest) != d['manifestSHA256']:
            raise OSError('Bewachter Lieferbeleg geändert')
        data = json.loads(manifest.read_bytes())
        if data.get('formatVersion') != 2 or data.get('sourceCommit') != d['revision']:
            raise OSError('Lieferrevision gehört nicht zum bewachten Releasebeleg')
        name = data['artifact']
        if not name or pathlib.Path(name).name != name:
            raise OSError('Ungültige bewachte Archivbindung')
        archive = manifest.parent / name
        if digest(archive) != data['artifactSHA256']:
            raise OSError('Bewachtes Lieferarchiv stimmt nicht')
        executable = pathlib.Path(d['deliveredPath'])
        bundle = executable.parents[2]
        if bundle.parent != pathlib.Path('/Applications') or bundle.suffix != '.app':
            raise OSError('Installierte Arbeitsapp ist nicht konkret gebunden')
        info = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
        if str(info['CFBundleVersion']) != str(data['build']) or info['CFBundleIdentifier'] != data['bundleID']:
            raise OSError('Tatsächlich installierte App gehört nicht zum Releasebeleg')
        if digest(executable) != d['sha256']:
            raise OSError('Installierte ausführbare Datei geändert')
        with zipfile.ZipFile(archive) as z:
            member = str(executable.relative_to(bundle.parent))
            with z.open(member) as stream:
                h = hashlib.sha256()
                for block in iter(lambda: stream.read(1024 * 1024), b''):
                    h.update(block)
            if h.hexdigest() != d['sha256']:
                raise OSError('Installierte App ist nicht der bewachte Kandidat')
        return dict(present=True)
    """#

    static let local = source + #"""

    try:
        result = delivery() if action == 'delivery' else local_probe()
        print(json.dumps(result))
    except Exception as error:
        print(json.dumps(dict(phase='held', detail=str(error)[:1500])))
    """#
}
