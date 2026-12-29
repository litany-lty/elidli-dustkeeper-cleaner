"""Isolated, cross-process handoff. Never uses the user's HOME, Docker or an existing service."""
import argparse
import base64
import http.client
import json
import os
from pathlib import Path
import secrets
import select
import socket
import subprocess
import sys
import tempfile
import time

def save(name, obj):
    target = root / name
    tmp = root / (name + '.new')
    with tmp.open('x') as handle:
        json.dump(obj, handle, ensure_ascii=False)
    os.replace(tmp, target)


def get(name):
    return json.loads((root / name).read_text())


def wait_for(name, timeout):
    end = time.monotonic() + timeout
    while not (root / name).is_file():
        assert time.monotonic() < end, 'waiting for ' + name
        time.sleep(0.15)
    return get(name)


def read_preview(port):
    c = http.client.HTTPConnection('127.0.0.1', port, timeout=4)
    try:
        c.request('GET', '/')
        r = c.getresponse()
        assert r.status == 200
        return r.read()
    finally:
        c.close()


def command(proc, **arg):
    proc.stdin.write(json.dumps(arg).encode() + b'\n')
    proc.stdin.flush()
    assert select.select([proc.stdout], [], [], 15)[0], 'control unresponsive'
    reply = json.loads(proc.stdout.readline())
    assert reply['ok']
    return reply.get('rows', [])


def audit_host():
    with socket.socket() as canary:
        canary.bind(('127.0.0.1', 0))
        canary.listen(1)
        canary.settimeout(3)
        proc = subprocess.Popen([binary, 'host'], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        start = time.monotonic()
        last, events, pids = None, [], set()
        while time.monotonic() - start < 480:
            rows = command(proc, op='policy' if last is None else 'pulse', auto=True, ready=True)
            if not (root / 'ready').exists():
                save('ready', True)
            short = sorted((r['name'], r['state'], len(r['owners']), r['pending'], r['transfers']) for r in rows)
            if short != last:
                events.append([round(time.monotonic()-start, 1), short])
                print(round(time.monotonic()-start, 1), short, flush=True)
                last = short
                save('events.json', events)
            save('snapshot', rows)
            active = {r['pid'] for r in rows if r['state'] in ('using', 'waiting', 'idle')}
            pids.update(active)
            if len(rows) == 5 and all(r['state'] == 'closed' for r in rows):
                assert len(pids) >= 5
                for port in [r['port'] for r in rows if r['kind'] == 'preview']:
                    with socket.socket() as free:
                        free.bind(('127.0.0.1', port))
                with socket.create_connection(canary.getsockname(), timeout=3) as client:
                    conn, _ = canary.accept()
                    with conn:
                        client.sendall(b'OK')
                        assert conn.recv(2) == b'OK'
                assert all(r['owners'] == [] and r['pending'] == 0 for r in rows)
                # Check actual OS census without sending even signal zero.
                living = {int(s) for s in subprocess.check_output(['/bin/ps', '-A', '-o', 'pid=']).split()}
                assert not pids & living
                proc.stdin.close()
                assert proc.wait(timeout=12) == 0
                proof = get('consumer.json')
                assert proof['handoffs'] == 1 and proof['still_serving']
                journal = get('.dustkeeper-pet/task-host/history.json')
                assert len(journal) == 5 and all(r['state'] == 'closed' for r in journal)
                save('passed.json', dict(verified=5, portsFree=2, workersGone=len(pids),
                                          unrelatedListenerHealthy=True, handoff=proof, history=len(journal)))
                print('PASS independent handoff, OS verification, untouched control, durable history', flush=True)
                return
            time.sleep(1.5)
        raise RuntimeError('handoff did not finish')


def produce(message):
    wait_for('ready', 15)
    a = Session('AI Alpha', executable=binary)
    for kind in ('memory', 'scratch', 'slot', 'preview'):
        r = a.create(kind, 'alpha-'+kind, data=b'' if kind == 'slot' else b'private')
        if kind != 'slot':
            assert a.get(r) == b'private'
        if kind == 'preview':
            assert read_preview(r['port']) == b'private'
    shared = a.create('preview', 'handoff', data=message.encode())
    assert read_preview(shared['port']) == message.encode()
    invitation = a.share(shared)
    save('handoff.private', dict(token=invitation, id=shared['id'], port=shared['port'], expected=message))
    save('producer.json', dict(created=5, offered=1, task=a.id))
    print('Alpha exercised 5 allocations and offered 1. Exiting without drop or cleanup.', flush=True)
    # Simulate an AI runner disappearing. No __exit__, signal or explicit release.
    os._exit(0)


def consume(message):
    secret = wait_for('handoff.private', 90)
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        rows = get('snapshot')
        if len(rows)==5 and all(not r['owners'] for r in rows) and any(r['state']=='waiting' for r in rows):
            break
        time.sleep(.25)
    else:
        raise AssertionError('producer did not disappear')
    with Session('AI Beta', executable=binary) as b:
        private = next(r for r in rows if r['name'] == 'alpha-memory')
        try:
            b.get(private)
            raise AssertionError('a displayed id granted access')
        except TaskUnavailable:
            pass
        shared = b.borrow(secret['token'])
        assert shared['id'] == secret['id'] and shared['port'] == secret['port']
        assert b.id != get('producer.json')['task']
        with Session('Replay', executable=binary) as replay:
            try:
                replay.borrow(secret['token'])
                raise AssertionError('invitation replay')
            except TaskUnavailable:
                pass
        (root / 'handoff.private').unlink()
        assert b.get(shared) == secret['expected'].encode()
        b.put(shared, message.encode())
        assert read_preview(shared['port']) == message.encode()
        print('Beta took over the same instance. Replayed invitation and private ID both refused.', flush=True)
        deadline = time.monotonic() + 130
        checks = 0
        while time.monotonic() < deadline:
            rows = get('snapshot')
            retained = next(r for r in rows if r['name']=='handoff')
            assert retained['state'] not in ('draining','closed','verifying','unknown')
            assert b.get(shared) == read_preview(shared['port']) == message.encode()
            checks += 1
            if sum(r['state']=='closed' for r in rows)==4 and retained['owners'] and checks >= 4:
                assert retained['owners'][0]['id']==b.id
                save('consumer.json', dict(handoffs=retained['transfers'], still_serving=True, samePort=True,
                      sameGeneration=True, independentReads=checks, deniedForeignID=True, rejectedReplay=True,
                      exclusiveClosed=4))
                print('Beta still served modified data after all four unclaimed resources were verified.', flush=True)
                break
            time.sleep(2)
        else:
            raise AssertionError('unused resources not verified')


def run_all():
    with tempfile.TemporaryDirectory(prefix='whale-agents-', dir='/private/tmp') as base:
        args=[sys.executable,'-IB',str(Path(__file__).resolve()),str(binary),base]
        host=subprocess.Popen([*args,'host'])
        try:
            subprocess.run([*args,'produce','task-A'],check=True,timeout=40)
            subprocess.run([*args,'consume','task-B'],check=True,timeout=220)
        finally:
            assert host.wait(timeout=490)==0


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('binary',type=Path)
    parser.add_argument('directory',type=Path,nargs='?')
    parser.add_argument('role',choices=['host','produce','consume'],nargs='?')
    parser.add_argument('message',nargs='?',default='preview')
    args=parser.parse_args()
    binary=args.binary.resolve(strict=True)
    sdk=binary.parent if (binary.parent/'whale_task.py').is_file() else Path(__file__).resolve().parents[1]
    sys.path.insert(0,str(sdk))
    from whale_task import Session, TaskUnavailable
    if not args.role:
        run_all()
    else:
        root=args.directory.resolve(strict=True)
        if (not str(root).startswith('/private/tmp/whale-') or root.stat().st_mode & 0o077
                or root.stat().st_uid!=os.getuid() or binary.name!='whale-task'):
            sys.exit('requires private disposable directory')
        os.umask(0o077)
        os.environ.update(HOME=str(root),TMPDIR=str(root),CFFIXED_USER_HOME=str(root))
        if args.role=='host':
            audit_host()
        elif args.role=='produce':
            produce(args.message)
        else:
            consume(args.message)

