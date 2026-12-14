extension ClaudeAPIConsole {
    /// Owns Ctrl+C input while retaining external signal handlers and restoring original attributes on exit.
    static let input = #"""
    async def main():
        global turn, interrupted, input_pending, input_digest, submitted_input
        loop = asyncio.get_running_loop()
        lines = asyncio.Queue()
        buffered = []
        frame_buffer = None
        frame_clear = False
        escape = ''
        pasting = False
        was_cr = False
        decoder = codecs.getincrementaldecoder('utf-8')('replace')
        original_terminal = termios.tcgetattr(sys.stdin) if sys.stdin.isatty() else None
        input_pending = lambda: bool(buffered or frame_buffer is not None or escape or pasting
                                     or decoder.getstate()[0] or not lines.empty())
        input_digest = lambda: (digest(''.join(buffered)) if buffered and not
                                (frame_buffer is not None or escape or pasting or decoder.getstate()[0]
                                 or not lines.empty()) else None)
        def echo(text):
            if original_terminal is not None and (not buffered or buffered[0] != '\x1e'):
                print(text, end='', flush=True)
        def submit():
            lines.put_nowait(''.join(buffered)); buffered.clear()
        def discard():
            nonlocal escape, pasting, was_cr, frame_buffer
            buffered.clear(); frame_buffer = None; escape = ''; pasting = False; was_cr = False; decoder.reset()
            while not lines.empty(): lines.get_nowait()
        def cancel_input():
            discard(); interrupt()
        def terminate():
            global stopping
            stopping = True; readiness(False); discard()
            loop.remove_reader(sys.stdin); lines.put_nowait(None)
        def received():
            nonlocal escape, pasting, was_cr, frame_buffer, frame_clear
            data = os.read(sys.stdin.fileno(), 4096)
            readiness(False)
            if not data: terminate(); return
            for character in decoder.decode(data):
                if character == '\x03': cancel_input(); continue
                if frame_buffer is not None:
                    if character == '\x04': terminate(); return
                    if character == '\x15': frame_buffer = None; continue
                    if character in ('\r', '\n'):
                        lines.put_nowait((''.join(frame_buffer), frame_clear)); frame_buffer = None
                        was_cr = character == '\r'
                    else: frame_buffer.append(character)
                    continue
                if character == '\x1e' and not pasting:
                    frame_clear = not input_pending(); frame_buffer = []; continue
                if escape or character == '\x1b':
                    escape += character
                    if escape in ('\x1b[200~', '\x1b[201~'):
                        pasting = escape == '\x1b[200~'; escape = ''
                    elif not any(marker.startswith(escape) for marker in ('\x1b[200~', '\x1b[201~')):
                        buffered.extend(escape); echo(escape); escape = ''
                    continue
                if character == '\n' and was_cr:
                    was_cr = False; continue
                was_cr = character == '\r'
                if was_cr: character = '\n'
                if pasting:
                    buffered.append(character); echo(character)
                elif character in ('\x7f', '\b'):
                    if buffered: buffered.pop(); echo('\b \b')
                elif character == '\x15':
                    echo('\b \b' * len(buffered)); buffered.clear()
                elif character == '\x04':
                    if buffered: submit()
                    else: terminate(); return
                elif character == '\n':
                    echo('\n'); submit()
                else:
                    buffered.append(character); echo(character)
            readiness(True)
        try:
            if original_terminal is not None:
                # Canonical PTYs truncate at MAX_CANON; keep the complete line in user space.
                tty.setcbreak(sys.stdin, termios.TCSANOW)
                mode = termios.tcgetattr(sys.stdin)
                mode[0] &= ~termios.ICRNL
                # Foreground SIGINT also reaches the retained CLI; dispatch Ctrl+C through our input handler.
                mode[3] &= ~termios.ISIG
                termios.tcsetattr(sys.stdin, termios.TCSANOW, mode)
            loop.add_reader(sys.stdin, received)
            loop.add_signal_handler(signal.SIGINT, cancel_input)
            loop.add_signal_handler(signal.SIGTERM, terminate)
            display('Claude API · API-Abrechnung · Guthaben und tatsächliche Abrechnung in der Console prüfen.')
            display('Auftrag eingeben. Ctrl+C unterbricht; Prozess beenden stoppt die native Ausführung.')
            print('\x1b[?2004h', end='', flush=True)
            prompt()
            while True:
                text = await lines.get()
                if text is None: break
                if isinstance(text, tuple):
                    if text[1]: await answer_frame(text[0])
                    readiness(True)
                elif '\x1e' in text: readiness(True)
                elif pending: await answered(text)
                elif not console_idle():
                    display('Ein Auftrag läuft oder ist ungeklärt. Auf die Antwort warten oder Ctrl+C drücken.')
                elif text.strip():
                    interrupted = False
                    submitted_input = {'id': str(uuid.uuid4()), 'digest': digest(text)}
                    readiness(False)
                    turn = asyncio.create_task(run_turn(text, submitted_input['id']))
                else: prompt()
        finally:
            try:
                await stop_process()
            finally:
                readiness(False)
                loop.remove_reader(sys.stdin)
                print('\x1b[?2004l', end='', flush=True)
                if original_terminal is not None:
                    termios.tcsetattr(sys.stdin, termios.TCSANOW, original_terminal)
    asyncio.run(main())
    """#
}
