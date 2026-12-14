import Foundation

/// Reuses the installed janitor's real flock, keep/process guards and exact remover, without aging policy.
enum TaskArtifactCleanupRemoteScript {
    static let source = TaskArtifactCleanupPlatformScript.source + #"""

    import contextlib, fcntl, importlib.machinery, importlib.util, pwd, socket
    user_home = pathlib.Path(pwd.getpwuid(os.getuid()).pw_dir)
    janitor_path = user_home / 'buildHost/toolchains/bin/buildHost-cleanup'

    def devices():
        output = run(['/usr/bin/xcrun', 'simctl', 'list', 'devices', '--json'])
        if output.returncode:
            raise OSError('Simulatorinventar nicht erreichbar')
        groups = json.loads(output.stdout)['devices']
        result = {}
        for runtime, items in groups.items():
            for item in items:
                key = item['udid'].upper()
                if key in result:
                    raise OSError('Mehrdeutige Simulatoridentität')
                result[key] = (runtime, item)
        return result

    def original_task_origin():
        origin = p / '.cockpit-task-artifact.json'
        entry = origin.lstat()
        if entry.st_uid != os.getuid() or entry.st_mode & 0o077 or digest(origin) != a['originSHA256']:
            raise OSError('Privater ursprünglicher Taskbeleg fehlt oder wurde geändert')
        if entry.st_birthtime > request['registeredAt'] or entry.st_mtime > request['registeredAt']:
            raise OSError('Ursprungsbeleg wurde nach der ursprünglichen Registrierung angelegt oder geändert')
        data = json.loads(origin.read_bytes())
        expected = dict(version=1, taskID=m['taskID'], sessionID=m['sessionID'], threadID=m['threadID'],
                        goalCreatedAt=m['goalCreatedAt'], sourceHead=m['sourceHead'], artifactID=a['id'],
                        identity=a['identity'], kind=a['kind'], disposition='obsoleteDevelopment',
                        handoffs=a['handoffs'])
        if data != expected:
            raise OSError('Objekt ist nicht dem ursprünglichen Task mit exakt diesem Retirement zugeordnet')
        goal_time = m['goalCreatedAt'] / (1000 if m['goalCreatedAt'] > 1000000000000 else 1)
        if p.lstat().st_birthtime < goal_time:
            raise OSError('Objekt bestand vor dem Originaltask; Taskownership nicht bewiesen')

    def remote():
        global mutating
        if socket.gethostname().split('.')[0].lower() != 'build-host':
            raise OSError('Falscher Build-Host; kein Effekt')
        kind = a['kind']
        if kind == 'scratch':
            allowed_parent = user_home / 'buildHost/scratch'
        elif kind == 'ssdScratch':
            allowed_parent = pathlib.Path('/Volumes/Daten/BuildHost/Scratch')
            if a['identity']['volumeUUID'] != 'ECA41777-8BB8-4520-A6EF-15102996F14B':
                raise OSError('Ungebundene SSD; kein Effekt')
        elif kind == 'simulator':
            allowed_parent = user_home / 'Library/Developer/CoreSimulator/Devices'
            if p.name != a['simulatorID']:
                raise OSError('Simulatorpfad stimmt nicht mit exakter UDID überein')
        else:
            raise OSError('Nicht unterstützte BuildHostobjektklasse')
        if p.parent != allowed_parent or os.path.realpath(p.parent) != str(p.parent):
            raise OSError('Kein direkt zugeordnetes Objekt oder umgebundene Eltern')
        installed = [pathlib.Path('/Applications/Terminal Cockpit.app'),
                     user_home / 'Applications/Terminal Cockpit.app', pathlib.Path(m['delivery']['deliveredPath'])]
        for item in installed:
            target = os.path.realpath(item)
            if target == a['identity']['realPath'] or target.startswith(a['identity']['realPath'] + '/'):
                raise OSError('Installierte Arbeitsapp oder konkrete Lieferung bleibt geschützt')
        loader = importlib.machinery.SourceFileLoader('task_cleanup_existing_janitor', str(janitor_path))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        janitor = importlib.util.module_from_spec(spec)
        loader.exec_module(janitor)
        with open(janitor.LOG_DIR / '.cleanup.lock', 'a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            inventory = devices() if kind == 'simulator' else None
            is_absent = absent(p, a['identity'])
            if is_absent:
                if inventory is not None and a['simulatorID'].upper() in inventory:
                    raise OSError('Simulatorregistrierung lebt trotz fehlendem Verzeichnis')
                return dict(present=False)
            require_identity(p, a['identity'])
            if action == 'reconcile':
                return dict(phase='unknown', detail='Originalobjekt noch vorhanden; Teilwirkung zuerst gezielt klären.')
            original_task_origin()
            handoffs()
            tree_guard()
            keep = janitor.load_keep()
            busy = janitor.busy_paths(strict=True)
            busy = busy | {os.path.realpath(item) for item in busy}
            reason = janitor.is_protected(p, keep, busy)
            if reason:
                raise OSError('Bestehende Janitorgrenze: ' + reason)
            if kind == 'scratch':
                janitor.selected_scratch_path(p)
            if inventory is not None:
                runtime, device = inventory[a['simulatorID'].upper()]
                if runtime != a['simulatorRuntime'] or device['name'] != a['simulatorName']:
                    raise OSError('Simulatoridentität geändert')
                if device['state'] != 'Shutdown' or a['simulatorID'] in keep or device['name'] in keep \
                        or janitor.PROTECTED_DEVICE_NAMES.search(device['name']):
                    raise OSError('Simulator ist aktiv, Keep oder Originaldatenabhängigkeit ungeklärt')
            volume, before = filesystem(p.parent)
            if action == 'probe':
                return dict(present=True, volumeUUID=volume, freeBytes=before)
            if action != 'remove':
                raise OSError('Unbekannter Effekt')
            require_identity(p, a['identity'])
            original_task_origin()
            if janitor.is_protected(p, janitor.load_keep(), busy):
                raise OSError('Keepbindung während Vorbereitung geändert')
            mutating = True
            if inventory is not None:
                current_runtime, current = devices()[a['simulatorID'].upper()]
                if (current_runtime, current['name'], current['state']) != (runtime, device['name'], 'Shutdown'):
                    raise OSError('Simulator während Vorbereitung geändert')
                output = run(['/usr/bin/xcrun', 'simctl', 'delete', a['simulatorID']])
                if output.returncode:
                    raise OSError('simctl delete fehlgeschlagen; keine erfolgreiche Entfernung gezählt')
                if a['simulatorID'].upper() in devices():
                    raise OSError('Simulator nach delete weiterhin registriert')
            else:
                remover = janitor.Remover(True)
                expected = a['identity']
                with contextlib.redirect_stdout(sys.stderr):
                    okay = remover.path(p, 'accepted integrated delivered original task closed',
                                        (expected['device'], expected['inode'], expected['mode']))
                if not okay:
                    raise OSError('Janitorentfernung fehlgeschlagen; Teilwirkung ungeklärt')
            if not absent(p, a['identity']):
                raise OSError('Objekt nach Entfernung weiterhin vorhanden')
            measured_volume, after = filesystem(p.parent)
            if measured_volume != volume:
                raise OSError('Dateisystem während Entfernung geändert')
            return dict(present=False, phase='removed', volumeUUID=volume, before=before, after=after,
                        detail='Exaktes eigenes Objekt entfernt; physische Absenz frisch bestätigt.')

    try:
        print(json.dumps(remote()))
    except Exception as error:
        print(json.dumps(dict(phase='unknown' if mutating else 'held', detail=str(error)[:1500])))
    """#
}
