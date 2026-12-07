# Offline App Server and native terminal fixture; this executes inside
# Bubblewrap. As the server, it serves one conversation at a time; as the
# terminal (--remote ... resume ID), it is a client of that server.
import json
import os
import select
import signal
import socket
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
import termios
import tty
if 'Wire' not in globals():
    from codex_wire import Wire

CLI = '/run/goblins/bin/goblin'
PROMPT = 'Check your Goblins inbox and process the next item.'

def cli(*args):
    return json.loads(subprocess.check_output([CLI, *args], stderr=subprocess.DEVNULL))

def serve(path):
    Path('/tmp/goblins-codex/server-args.json').write_text(json.dumps(sys.argv[1:]))
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(path)
    listener.listen()
    clients = []
    lock = threading.RLock()
    rollouts = Path(os.environ['CODEX_HOME']) / 'goblins-test-rollouts'
    rollouts.mkdir(exist_ok=True)
    state = {'approval': 'on-request', 'sandbox': {'type':'dangerFullAccess'}, 'thread': str(uuid.uuid4()), 'name': None, 'status': {'type': 'idle'}, 'turn': None, 'queue': [], 'items': []}
    def send(c, value):
        wire, write_lock = c
        try:
            with write_lock: wire.send(value)
        except (OSError, EOFError): pass
    def event(method, params, **fields):
        for c in clients[:]: send(c, {'method': method, 'params': params, **fields})
    def status(value):
        state['status'] = value
        event('thread/status/changed', {'threadId': state['thread'], 'status': value})
    def start(text, client_id):
        status({'type': 'active', 'activeFlags': []})
        item = {'type': 'userMessage', 'id': str(uuid.uuid4()), 'clientId': client_id, 'content': [{'type': 'text', 'text': text}]}
        turn, started = str(uuid.uuid4()), int(time.time() * 1000)
        state['turn'] = {'id': turn, 'status': 'inProgress'}
        parent = state['thread']
        def boundary(method, outcome):
            event(method, {'threadId': parent, 'turn': {'id': turn, 'status': outcome}})
        boundary('turn/started', 'inProgress')
        state['items'].append({'item': item, 'turnId': turn, 'startedAtMs': started, 'completedAtMs': None})
        event('item/started', {'threadId': parent, 'turnId': turn, 'item': item, 'startedAtMs': started})
        def work():
            outcome = 'completed'
            if text in ('busy', 'busy-boundary'):
                deadline = time.monotonic() + 15
                while not Path('/tmp/fake-codex-release').exists():
                    if time.monotonic() >= deadline:
                        raise RuntimeError('test did not release the busy turn')
                    time.sleep(.01)
            elif text in ('failed', 'interrupted', 'auth-failed'):
                outcome = 'failed' if text == 'auth-failed' else text
            elif text == 'notifier-fail':
                for path in Path('/proc').glob('[0-9]*/cmdline'):
                    try:
                        if b'goblins-codex\x00run\x00' in path.read_bytes(): os.kill(int(path.parent.name), signal.SIGTERM)
                    except (OSError, ValueError): pass
            elif text.split('\n', 1)[0] == PROMPT:
                while True:
                    item = cli('inbox', 'next')
                    if item['message'] is None: break
                    args = [item['message']['id'], '--claim-generation', str(item['claim_generation'])]
                    if item['message'].get('operation'): cli('inbox', 'complete', *args)
                    else: cli('reply', *args, '--message', 'processed: ' + item['message']['body'])
            else: raise RuntimeError('unexpected human text: ' + repr(text))
            with lock:
                if text == 'interrupted':
                    input_flag, approval_flag = 'waitingOnUserInput', 'waitingOnApproval'
                    status({'type': 'active', 'activeFlags': [input_flag]})
                    event('item/tool/requestUserInput', {'threadId': parent, 'turnId': turn}, id=100)
                    status({'type': 'active', 'activeFlags': [input_flag, approval_flag]})
                    event('item/commandExecution/requestApproval', {'threadId': parent, 'turnId': turn}, id=101)
                    status({'type': 'active', 'activeFlags': [input_flag]})
                    event('serverRequest/resolved', {'threadId': parent, 'requestId': 101})
                status({'type': 'systemError' if text == 'auth-failed' else 'idle'})
            if text == 'busy-boundary':
                with lock:
                    event('turn/completed', {'threadId': 'background-child',
                                             'turn': {'id': turn, 'status': 'completed'}})
                deadline = time.monotonic() + 15
                while not Path('/tmp/fake-codex-complete').exists():
                    if time.monotonic() >= deadline:
                        raise RuntimeError('test did not release the turn completion event')
                    time.sleep(.01)
            with lock:
                state['turn'] = None
                boundary('turn/completed', outcome)
                if text == 'interrupted':
                    event('serverRequest/resolved', {'threadId': parent, 'requestId': 100})
                if text in ('busy', 'busy-boundary'):
                    event('thread/status/changed', {'threadId': 'background-child',
                                                    'status': {'type': 'active', 'activeFlags': []}})
                    event('item/completed', {'threadId': parent, 'turnId': turn,
                                             'item': {'type': 'commandExecution', 'id': 'late-command'}})
                schedule()
        threading.Thread(target=work, daemon=True).start()
        return {'turn': {'id': turn, 'status': 'inProgress'}}
    def schedule():
        if state['status']['type'] == 'idle' and state['turn'] is None and state['queue']:
            q = state['queue'].pop(0)
            start(q['input'][0]['text'], q['clientUserMessageId'])
    def client(peer):
        c = (Wire(peer, False), threading.Lock())
        clients.append(c)
        try:
            while True:
                request = c[0].receive()
                method, params = request.get('method'), request.get('params', {})
                if not method or 'id' not in request: continue
                with lock:
                    error = None
                    thread = lambda: {'id': state['thread'], 'status': state['status'], 'cwd': os.getcwd(), 'name': state['name'], 'ephemeral': False,
                                      'turns': [state['turn']] if params.get('includeTurns') and state['turn'] else []}
                    if method == 'initialize': result = {'userAgent': 'fake-codex/0.174.0'}
                    elif method == 'thread/start':
                        Path('/tmp/goblins-codex/start-params.json').write_text(json.dumps(params))
                        state['approval'] = params['approvalPolicy']
                        result = {'thread': thread(), 'approvalPolicy':state['approval'], 'sandbox':state['sandbox']}
                    elif method == 'thread/name/set':
                        state['name'] = params['name']
                        (rollouts / state['thread']).touch()
                        result = {}
                    elif method == 'thread/loaded/list': result = {'data': [state['thread']], 'nextCursor': None}
                    elif method == 'config/read': result = {'config': {'approval_policy': None}}
                    elif method in ('thread/read', 'thread/resume'):
                        requested = params['threadId']
                        if requested == state['thread']:
                            result = {'thread': thread(), 'approvalPolicy': state['approval'], 'sandbox': state['sandbox']}
                        elif requested not in {rollout.name for rollout in rollouts.iterdir()}:
                            result, error = None, {'code': -32600, 'message': 'no rollout found for thread'}
                        elif method == 'thread/read':
                            result = {'thread': {**thread(), 'id': requested, 'status': {'type': 'notLoaded'}}}
                        elif 'approvalPolicy' in params and not state['items']:
                            # Recreate loads a saved thread with the new goblin's policy.
                            Path('/tmp/goblins-codex/resume-params.json').write_text(json.dumps(params))
                            state['thread'] = requested
                            state['name'] = 'Resumed thread'
                            state['approval'] = params['approvalPolicy']
                            result = {'thread': thread(), 'approvalPolicy': state['approval'], 'sandbox': state['sandbox']}
                        else:
                            result, error = None, {'code': -32600, 'message': 'thread not loaded'}
                    elif method == 'thread/settings/update':
                        state['approval'] = params['approvalPolicy']
                        state['sandbox'] = params['sandboxPolicy']
                        result = {}
                    elif method == 'thread/unsubscribe': result = {}
                    elif method == 'thread/items/list': result = {'data': list(reversed(state['items'])), 'nextCursor': None, 'backwardsCursor': None}
                    elif method == 'thread/queue/list': result = {'data': state['queue'][:], 'nextCursor': None}
                    elif method == 'thread/queue/add':
                        q = {'id': str(uuid.uuid4()), 'clientUserMessageId': params['clientUserMessageId'], 'input': params['input']}
                        with Path('/tmp/goblins-codex/queue-add.jsonl').open('a') as log:
                            log.write(json.dumps(q) + '\n')
                        state['queue'].append(q)
                        result = {'queuedSubmission': q}
                    elif method == 'thread/queue/start':
                        if not state['queue'] or state['queue'][0]['id'] != params['queuedSubmissionId']:
                            error = {'code': -32600, 'message': 'queued submission no longer exists'}
                        elif state['status']['type'] != 'idle' or state['turn'] is not None:
                            error = {'code': -32600, 'message': 'thread already has an active or pending turn'}
                        result = {}
                    elif method == 'turn/start': result = start(params['input'][0]['text'], params.get('clientUserMessageId'))
                    else: raise RuntimeError('unexpected method: ' + method)
                    send(c, {'id': request['id'], **({'error': error} if error else {'result': result})})
                    schedule()
        except (OSError, EOFError): pass
        finally:
            clients.remove(c)
            c[0].close()
    while True:
        peer, _ = listener.accept()
        threading.Thread(target=client, args=(peer,), daemon=True).start()

if '--version' in sys.argv:
    print('codex-cli 0.174.0')
    sys.exit(0)
if sys.argv[1:2] == ['app-server']:
    serve(sys.argv[sys.argv.index('--listen') + 1].removeprefix('unix://'))
    sys.exit(0)

wire = Wire.connect(sys.argv[sys.argv.index('--remote') + 1].removeprefix('unix://'))
wire.send({'id': 1, 'method': 'initialize', 'params': {'clientInfo': {'name': 'native', 'version': '0.1'}}})
while wire.receive().get('id') != 1: pass
wire.send({'method': 'initialized'})
Path('/tmp/goblins-codex/native-args.json').write_text(json.dumps(sys.argv[1:]))
wire.send({'id': 2, 'method': 'thread/resume', 'params': {'threadId': sys.argv[sys.argv.index('resume') + 1]}})
while (result := wire.receive()).get('id') != 2: pass
thread = result['result']['thread']['id']
draft = b''
active = False
connected = True
serial = 2
write_lock = threading.Lock()
def redraw():
    Path('/tmp/goblins-codex/native-status.json').write_text(json.dumps({'active':active,'draft':draft.decode(errors='replace')}))
    with write_lock:
        sys.stdout.write('\x1b[2J\x1b[H' + ('Working (esc to interrupt)\x1b[?25l' if active else '› ' + draft.decode(errors='replace') + '\x1b[?25h'))
        sys.stdout.flush()
def events():
    global active, connected
    while True:
        try: v = wire.receive()
        except (EOFError, OSError):
            connected = False
            active = False
            redraw()
            return
        params = v.get('params', {})
        view = (params.get('status') if params.get('threadId') == thread else None) if v.get('method') == 'thread/status/changed' else v.get('result', {}).get('thread', {}).get('status')
        if view:
            active = view['type'] == 'active'
            redraw()
threading.Thread(target=events, daemon=True).start()
old = termios.tcgetattr(0)
tty.setraw(0)
try:
    redraw()
    while True:
        # A PTY read can contain several submitted lines. Drain those before
        # waiting for more input, including an exit already in the buffer.
        if b'\r' not in draft:
            if not select.select([0], [], [], .5)[0]:
                if not connected: continue
                serial += 1
                try: wire.send({'id':serial,'method':'thread/read','params':{'threadId':thread,'includeTurns':False}})
                except OSError: connected = False
                continue
            data = os.read(0, 4096)
            if not data: break
            draft += data
            draft = draft.replace(b'\x1b[I', b'').replace(b'\x1b[O', b'')
        if b'\r' in draft:
            submitted, draft = draft.split(b'\r', 1)
            text = submitted.replace(b'\x1b[200~', b'').replace(b'\x1b[201~', b'').decode()
            if text == 'exit': break
            serial += 1
            wire.send({'id': serial, 'method': 'turn/start', 'params': {'threadId': thread, 'input': [{'type': 'text', 'text': text}]}})
        redraw()
finally:
    wire.close()
    termios.tcsetattr(0, termios.TCSANOW, old)
