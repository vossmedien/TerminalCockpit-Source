import Foundation

enum ClaudeAPIConsolePrompts {
    static let source = #"""
    def question_identity():
        if not pending or pending['request'].get('tool_name') != 'AskUserQuestion': return None
        request = pending['request']
        questions = request.get('input', {}).get('questions', [])
        index = pending.get('question_index', 0)
        if not request.get('tool_use_id') or index >= len(questions): return None
        return {'request_id': pending['request_id'], 'tool_use_id': request['tool_use_id'],
                'index': index, 'digest': digest(questions[index].get('question', ''))}
    async def answer_frame(text):
        # A stale/partial frame must never become a normal user turn or answer a successor question.
        try:
            frame = json.loads(text)
            assert isinstance(frame, dict) and isinstance(frame.get('text'), str)
            uuid.UUID(frame['id'])
        except (ValueError, KeyError, TypeError, AttributeError, AssertionError): return
        if (frame.get('instance_id') != instance_id or frame.get('session_id') != config['session']
                or not question_identity() or frame.get('question') != question_identity()
                or frame.get('answer_digest') != digest(frame['text'])
                or not child or child.returncode is not None or stopping or interrupted or input_pending()): return
        await answered(frame['text'], {'question': frame['question'], 'id': frame['id'],
                                      'digest': digest(frame['text'])})
    async def response(event, value):
        return await send({'type': 'control_response', 'response': {'subtype': 'success',
            'request_id': event['request_id'], 'response': value}})
    async def requested(event):
        global pending
        request = event.get('request', {})
        if request.get('subtype') != 'can_use_tool':
            display('Nicht unterstützte native Rückfrage: ' + str(request.get('subtype')))
            await send({'type': 'control_response', 'response': {'subtype': 'error',
                'request_id': event['request_id'], 'error': 'Host does not support this request.'}})
            return
        if pending:
            await response(event, {'behavior': 'deny', 'message': 'A user decision is already pending.'})
            return
        pending = event
        if request.get('tool_name') == 'AskUserQuestion':
            pending['answers'] = {}
            pending['question_index'] = 0
            show_question()
        else:
            display('Native Werkzeugfreigabe: ' + str(request.get('tool_name')))
            display(json.dumps(request.get('input', {}), ensure_ascii=False))
            display('1. Ablehnen  2. Diesen Aufruf erlauben')
            prompt()
    def show_question():
        questions = pending['request'].get('input', {}).get('questions', [])
        if pending['question_index'] >= len(questions): return
        question = questions[pending['question_index']]
        display(question.get('question', 'Rückfrage'))
        for number, option in enumerate(question.get('options', []), 1):
            display(str(number) + '. ' + option.get('label', '') + ' · ' + option.get('description', ''))
        display('Nummer oder eigene Antwort' + ('; mehrere Nummern mit Komma' if question.get('multiSelect') else ''))
        prompt()
    async def answered(text, acknowledgement=None):
        global pending, answered_question
        event = pending
        request = event['request']
        original = request.get('input', {})
        if request.get('tool_name') != 'AskUserQuestion':
            if text.strip() not in ('1', '2'):
                display('Bitte 1 (ablehnen) oder 2 (erlauben) wählen.'); prompt(); return
            pending = None
            await response(event, {'behavior': 'allow', 'updatedInput': original} if text.strip() == '2'
                else {'behavior': 'deny', 'message': 'User denied this tool call.'})
            return
        questions = original.get('questions', [])
        if not questions:
            pending = None
            await response(event, {'behavior': 'deny', 'message': 'No questions supplied.'}); return
        question = questions[event['question_index']]
        answer = text.strip()
        if not answer: display('Bitte eine Antwort eingeben.'); prompt(); return
        choices = [part.strip() for part in answer.split(',')]
        if all(part.isdigit() for part in choices):
            options = question.get('options', [])
            indices = [int(part) - 1 for part in choices]
            invalid = any(index < 0 or index >= len(options) for index in indices)
            if invalid or (len(indices) > 1 and not question.get('multiSelect')):
                display('Ungültige Auswahl.'); prompt(); return
            answer = ', '.join(options[index]['label'] for index in indices)
        answers = {**event['answers'], question['question']: answer}
        if event['question_index'] + 1 < len(questions):
            event['answers'] = answers; event['question_index'] += 1
            if acknowledgement: answered_question = acknowledgement; display(text)
            show_question(); return
        sent = await response(event, {'behavior': 'allow', 'updatedInput': {**original, 'answers': answers}})
        if pending is event:
            pending = None
            if sent and not stopping and not interrupted and acknowledgement:
                answered_question = acknowledgement; display(text)
        readiness(False)
    """#
}
