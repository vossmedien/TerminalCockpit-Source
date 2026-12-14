import Foundation

/// Adapts terminal lines and native SDK control messages, without implementing tools or an agent.
/// Protocol source: anthropics/claude-agent-sdk-python, _internal/query.py and subprocess_cli.py.
enum ClaudeAPIConsole {
    static let source = prelude + "\n" + ClaudeAPIConsolePrompts.source + "\n"
        + ClaudeAPIConsoleInitialization.source + "\n" + presentation + "\n"
        + ClaudeAPIConsoleRuntime.source + "\n" + input

    private static let prelude = #"""
    import asyncio, codecs, hashlib, json, math, os, re, signal, sys, termios, time, tty, uuid
    config = json.loads(sys.argv[1])
    child = None
    pending = None
    turn = None
    reader = None
    initialized = None
    active_submission = None
    native_submitted = False
    turn_result = None
    native_busy = False
    protocol_failed = False
    cancel_request = None
    cancel_ack = False
    cancel_result = False
    stopping = False
    interrupted = False
    input_pending = lambda: False
    input_digest = lambda: None
    instance_id = str(uuid.uuid4())
    submitted_input = None
    accepted_input = None
    answered_question = None
    def digest(text): return hashlib.sha256(text.encode('utf-8')).hexdigest()
    def record_cost(event):
        path, account = config.get('cost_snapshot'), config.get('cost_account_id')
        if not path or not account or event.get('session_id') != config['session']: return
        value = event.get('total_cost_usd')
        if (isinstance(value, bool) or not isinstance(value, (int, float))
                or not math.isfinite(value) or value < 0): return
        if value == 0 and (event.get('is_error') or event.get('subtype') != 'success'): return
        temporary = path + '.tmp-' + str(os.getpid())
        try:
            with open(temporary, 'w', encoding='utf-8') as snapshot:
                os.chmod(temporary, 0o600)
                json.dump({'account_id': account, 'session_id': config['session'],
                           'total_cost_usd': str(value), 'captured_at': time.time()}, snapshot)
            os.replace(temporary, path)
        except OSError:
            try: os.unlink(temporary)
            except OSError: pass
    def display(value):
        text = re.sub(r'sk-ant-[A-Za-z0-9_-]+', '[API-Schlüssel verborgen]', str(value))
        print(text, flush=True)
    def prompt():
        readiness(True)
        print('❯ ', end='', flush=True)
    def console_idle():
        connected = child is None or (child.returncode is None and initialized and initialized.done()
                                      and initialized.result() and not child.stdin.is_closing())
        return (connected and pending is None and active_submission is None and not native_busy
                and not stopping and not interrupted and not protocol_failed and (turn is None or turn.done()))
    def readiness(ready):
        path = config.get('readiness')
        if not path: return
        idle = console_idle()
        ready = bool(ready and idle and not input_pending())
        temporary = path + '.tmp-' + str(os.getpid())
        try:
            with open(temporary, 'w', encoding='utf-8') as receipt:
                os.chmod(temporary, 0o600)
                json.dump({'session_id': config['session'], 'pid': os.getpid(), 'ready': ready,
                           'instance_id': instance_id, 'accepted_input': accepted_input,
                           'submitted_input': submitted_input,
                           'pending_question': question_identity(),
                           'question_ready': bool(question_identity() and child and child.returncode is None
                                                  and not stopping and not interrupted and not input_pending()),
                           'answered_question': answered_question,
                           'draft_digest': input_digest() if idle else None}, receipt)
            os.replace(temporary, path)
        except OSError:
            display('Die API-Eingabebereitschaft konnte nicht bestätigt werden.')
    async def send(value):
        if child and child.stdin and not child.stdin.is_closing():
            child.stdin.write((json.dumps(value) + '\n').encode())
            await child.stdin.drain()
            return True
        return False
    """#

    private static let presentation = #"""
    def show_message(event, state):
        kind = event.get('type')
        if kind == 'assistant' and event.get('parent_tool_use_id') is None:
            for block in event.get('message', {}).get('content', []):
                if block.get('type') == 'text':
                    display(block.get('text', '')); state['text_seen'] = True
                elif block.get('type') == 'tool_use':
                    name = init_text(block.get('name')) or 'Werkzeug'
                    state['tools'][block.get('id')] = name
                    details = block.get('input', {})
                    summary = init_text(details.get('description') or details.get('file_path'))
                    display('Werkzeug: ' + name + (' · ' + summary[:400] if summary else ''))
        elif kind == 'user' and event.get('parent_tool_use_id') is None:
            for block in event.get('message', {}).get('content', []):
                if block.get('type') == 'tool_result':
                    name = state['tools'].pop(block.get('tool_use_id'), None)
                    if name:
                        display(('⚠ ' if block.get('is_error') else '✓ ') + name
                                + (' fehlgeschlagen' if block.get('is_error') else ' abgeschlossen'))
        elif kind == 'result':
            record_cost(event)
            if event.get('is_error'):
                failures = event.get('errors') or [event.get('result') or event.get('subtype', 'Fehler')]
                display('Claude-API-Fehler: ' + '\n'.join(failures))
            elif not state['text_seen']:
                display(event.get('result') or 'Auftrag beendet.')
            if event.get('total_cost_usd') is not None:
                display('Lokale Kostenschätzung (USD): ' + str(event['total_cost_usd'])
                        + ' · kein Credit-Restbestand')
        elif kind == 'system' and event.get('subtype') == 'init':
            show_native_initialization(event)
        elif kind == 'system' and event.get('subtype') in ('permission_denied', 'warning'):
            display(event.get('message') or event.get('subtype'))
    """#
}
