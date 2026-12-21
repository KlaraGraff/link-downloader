"""Replay Telegram protocol fixtures offline. For disposable test accounts only,
--live reads JSON [[method, params, timeout_seconds], ...] from stdin. Use $sid
for the last tgOpen session and $first:N for the first N file IDs.
"""
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.check_links import ROOT, diagnostic


def requests_for_engine(requests, examples, download):
    for item in requests:
        method = item[0]
        params = item[1] if len(item) > 1 else {}
        # Reject unknown keys (including alternate spellings accepted by Go)
        # and keep all file destinations under our own temporary root.
        if method not in examples or not params.keys() <= examples[method]['request']['params'].keys():
            raise ValueError
        if method == 'tgDownload':
            params['saveDir'] = str(download)
        yield method, params, item[2] if len(item) > 2 else 60


def read_replies(stream, replies):
    try:
        for line in stream:
            msg = json.loads(line)
            if msg.get('id'):
                replies.put(msg)
    finally:
        replies.put(None)


def exchange(proc, requests):
    replies = queue.Queue()
    threading.Thread(target=read_replies, args=(proc.stdout, replies), daemon=True).start()
    sid, items, passed = '', [], 0
    for rid, (method, params, timeout) in enumerate(requests, 1):
        if params.get('sessionId') == '$sid':
            params['sessionId'] = sid
        ids = params.get('ids')
        if isinstance(ids, str) and ids.startswith('$first:'):
            params['ids'] = [item['id'] for item in items[:int(ids[7:])]]
        msg = {'id': rid, 'method': method, 'params': params}
        proc.stdin.write((json.dumps(msg) + '\n').encode())
        proc.stdin.flush()
        reply = replies.get(timeout=timeout)
        if not reply or reply.get('id') != rid:
            raise ValueError
        if reply.get('error'):
            continue
        result = reply.get('result') or {}
        if method == 'tgOpen':
            sid, items = result.get('sessionId'), result.get('postItems') or []
        if method == 'tgScan':
            items = result.get('items') or []
        passed += 1
    return passed, len(requests)


def engine_path():
    exe = Path(ROOT, 'pan', 'bin', 'pan-engine.exe' if os.name == 'nt' else 'pan-engine')
    if sys.platform == 'darwin' and not exe.is_file():
        exe = Path(ROOT, 'build', 'pan-engine')
    if not exe.is_file():
        raise FileNotFoundError
    return str(exe)


def rpc(root, live):
    examples = {m['request']['method']: m for m in
                json.loads(Path(ROOT, 'pan', 'protocol.json').read_text(encoding='utf-8'))['methods']
                if m['request']['method'].startswith('tg')}
    download = Path(root, 'download')
    if not live:
        from io import BytesIO
        from types import SimpleNamespace
        requests, replies = [], BytesIO()
        for rid, example in enumerate(examples.values(), 1):
            req = example['request']
            requests.append([req['method'], req['params'].copy()])
            replies.write((json.dumps(dict(example['reply'], id=rid)) + '\n').encode())
        replies.seek(0)
        return exchange(SimpleNamespace(stdin=BytesIO(), stdout=replies),
                        list(requests_for_engine(requests, examples, download)))

    requests = list(requests_for_engine(json.load(sys.stdin), examples, download))
    if not requests:
        raise ValueError
    data = Path(root, 'pan')
    data.mkdir()
    download.mkdir()
    exe = engine_path()
    env = dict(os.environ, PAN_ENGINE_KEY=os.urandom(32).hex())
    with subprocess.Popen([exe, '-data', str(data), '-download', str(download)],
                          cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        try:
            result = exchange(proc, requests)
            proc.stdin.close()
            if proc.wait(timeout=10):
                raise ValueError
            return result
        finally:
            if proc.poll() is None:
                proc.kill()


if __name__ == '__main__':
    sys.exit(diagnostic(rpc, sys.argv[1:]))
