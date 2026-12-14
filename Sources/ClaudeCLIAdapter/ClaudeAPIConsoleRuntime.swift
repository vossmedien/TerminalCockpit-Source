/// Keeps the native bidirectional channel alive across turns and background task completions.
enum ClaudeAPIConsoleRuntime {
    static let source = #"""
    async def errors(stream):
        async for line in stream:
            display(line.decode(errors='replace').rstrip())
    async def end_child():
        process = child
        if process and process.returncode is None:
            try: process.terminate()
            except ProcessLookupError: return
            try: await asyncio.wait_for(process.wait(), 5)
            except asyncio.TimeoutError:
                try: process.kill()
                except ProcessLookupError: pass
                await process.wait()
    def settle_interrupt():
        global interrupted, cancel_request, native_busy
        if not (cancel_ack and cancel_result): return
        interrupted = False; cancel_request = None; native_busy = False
        if turn_result and not turn_result.done(): turn_result.set_result(None)
        elif not stopping: prompt()
    def complete_result(event):
        global native_busy, cancel_result, protocol_failed
        if event.get('session_id') != config['session'] or event.get('parent_tool_use_id') is not None: return
        identities = event.get('user_message_uuids')
        identities = identities if isinstance(identities, list) else []
        identities = identities + [event.get('user_message_uuid')]
        # A background continuation's result cannot complete a submitted user message.
        if active_submission and active_submission not in identities: return
        if pending:
            protocol_failed = True
            display('Auftragsergebnis bei offener Rückfrage; keine neue Eingabe freigegeben.'); return
        native_busy = False
        if interrupted:
            cancel_result = True; settle_interrupt()
        elif turn_result and not turn_result.done(): turn_result.set_result(None)
        elif not stopping: prompt()
        return True
    async def handle_event(event, initial_id, initial, state):
        global pending, native_busy, cancel_ack, protocol_failed
        kind = event.get('type')
        if kind == 'control_response':
            response_value = event.get('response', {})
            request_id = response_value.get('request_id')
            if request_id == initial_id and not initial.done():
                initial.set_result(response_value.get('subtype') == 'success')
            elif request_id == cancel_request:
                cancel_ack = response_value.get('subtype') == 'success'
                if not cancel_ack:
                    protocol_failed = True
                    display('Native Unterbrechung nicht bestätigt; keine neue Eingabe freigegeben.')
                settle_interrupt()
        elif kind == 'control_request':
            native_busy = True
            if interrupted:
                await response(event, {'behavior': 'deny', 'message': 'User interrupted this turn.'})
            else: await requested(event)
        elif kind == 'control_cancel_request':
            if pending and event.get('request_id') == pending['request_id']:
                pending = None; readiness(False); display('Die native Rückfrage wurde abgebrochen.')
        else:
            if kind in ('assistant', 'stream_event') and event.get('parent_tool_use_id') is None:
                native_busy = True; readiness(False)
            show_message(event, state)
            if kind == 'result' and complete_result(event): state['text_seen'] = False
    async def read_child(process, initial_id, initial):
        global child, reader, initialized, pending, native_busy, protocol_failed
        error_task = asyncio.create_task(errors(process.stderr))
        state = {'text_seen': False, 'tools': {}}
        try:
            async for line in process.stdout:
                event = json.loads(line)
                if not isinstance(event, dict): raise ValueError('Invalid native message')
                await handle_event(event, initial_id, initial, state)
            await process.wait()
            await error_task
        except Exception:
            protocol_failed = True
            display('Die native Claude-API-Verbindung konnte nicht abgeschlossen werden.')
            await end_child()
        finally:
            if not initial.done(): initial.set_result(False)
            if turn_result and not turn_result.done():
                if native_submitted:
                    protocol_failed = True
                    display('Kein zugeordnetes Auftragsergebnis; keine Wiederholung oder neue Eingabe.')
                turn_result.set_result(None)
            if os.path.isfile(config['transcript']): config['requiresTranscript'] = True
            if child is process:
                child = None; reader = None; initialized = None; pending = None; native_busy = False
            if not stopping: prompt()
    async def ensure_child():
        global child, reader, initialized
        if child is not None:
            return child.returncode is None and await initialized
        if config['requiresTranscript'] and not os.path.isfile(config['transcript']):
            display('Die ursprüngliche Claude-Konversation fehlt. Kein frischer Ersatzstart.'); return False
        start = '--resume' if os.path.isfile(config['transcript']) else '--session-id'
        initial = asyncio.get_running_loop().create_future()
        initialized = initial
        # Image tool results can exceed the native stream reader's default 64 KiB line limit.
        child = await asyncio.create_subprocess_exec(
            config['executable'], *config['arguments'], start, config['session'],
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE, limit=64 * 1024 * 1024)
        initial_id = str(uuid.uuid4())
        reader = asyncio.create_task(read_child(child, initial_id, initial))
        if stopping or interrupted:
            await end_child(); return False
        await send({'type': 'control_request', 'request_id': initial_id,
                    'request': {'subtype': 'initialize', 'hooks': None}})
        if not await initial:
            await end_child()
            display('Claude konnte nicht initialisiert werden.'); return False
        return True
    async def run_turn(text, submission_id=None):
        global active_submission, turn_result, turn, accepted_input, interrupted, protocol_failed, native_submitted
        if stopping or interrupted or protocol_failed or active_submission: return
        active_submission = submission_id or str(uuid.uuid4())
        turn_result = asyncio.get_running_loop().create_future()
        admission = active_submission
        readiness(False)
        try:
            if not await ensure_child() or stopping or interrupted: return
            native_submitted = True
            sent = await send({'type': 'user', 'uuid': admission, 'session_id': config['session'],
                              'parent_tool_use_id': None, 'message': {'role': 'user', 'content': text}})
            if not sent: raise RuntimeError('Native input closed')
            accepted_input = {'id': admission, 'digest': digest(text)}
            readiness(False)
            await turn_result
        except Exception:
            protocol_failed = True
            display('Die native Eingabe ist nicht bestätigt; keine automatische Wiederholung.')
        finally:
            active_submission = None; turn_result = None; turn = None; native_submitted = False
            if not accepted_input or accepted_input['id'] != admission: interrupted = False
            if not stopping: prompt()
    async def cancel_turn(request_id, process, submission):
        global protocol_failed
        if (not interrupted or cancel_request != request_id or child is not process
                or active_submission != submission): return
        if (not initialized or not initialized.done() or not initialized.result()
                or (active_submission and not native_submitted)):
            await end_child(); return
        try:
            if await send({'type': 'control_request', 'request_id': request_id,
                           'request': {'subtype': 'interrupt'}}): return
        except Exception: pass
        protocol_failed = True
        display('Native Unterbrechung konnte nicht gesendet werden.')
    async def stop_process():
        global stopping
        stopping = True; readiness(False)
        await end_child()
        if turn: await turn
        if reader: await reader
    def interrupt():
        global interrupted, pending, cancel_request, cancel_ack, cancel_result
        if interrupted: return
        if (turn_result and not turn_result.done()) or native_busy or pending:
            interrupted = True; pending = None
            cancel_request = str(uuid.uuid4()); cancel_ack = False; cancel_result = False
            readiness(False)
            display('Der Claude-API-Auftrag wird unterbrochen.')
            asyncio.create_task(cancel_turn(cancel_request, child, active_submission))
        else:
            display('Eingabe abgebrochen.'); prompt()
    """#
}
