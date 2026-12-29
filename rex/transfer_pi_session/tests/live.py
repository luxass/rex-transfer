"""Disposable cross-host acceptance. No model calls unless --one-request is explicit."""
import argparse
import hashlib
import json
from pathlib import Path
import os
import secrets
import shlex
import shutil
import subprocess
import time
import uuid
from datetime import datetime, timezone

parser = argparse.ArgumentParser()
parser.add_argument('host', choices=['devbox-1', 'devbox-2', 'devbox-3'])
parser.add_argument('--home-only', action='store_true')
parser.add_argument('--one-request', action='store_true')
args = parser.parse_args()
label = 'rex-trial-' + secrets.token_hex(10)
base = Path.home() / label
ssh = ['ssh', '-oBatchMode=yes', '-oConnectTimeout=6', '-oForwardAgent=no', 'agent@' + args.host, 'sh -s']
owned = {}


def run(cmd, *, body=None, cwd=None, timeout=40, expect=True):
    p = subprocess.run(cmd, input=body, cwd=cwd, text=True, capture_output=True, timeout=timeout)
    if expect != (p.returncode == 0):
        raise RuntimeError(f'{cmd[0]} exit {p.returncode}: {p.stderr[-500:]}' + (p.stdout[-800:] if 'live.lua' in cmd else ''))
    return p.stdout + (p.stderr if not expect else '')


def remote(script):
    return run(ssh, body='set -eu\numask 077\n' + script + '\n').strip()


def rex(away, *parts):
    cmd = ['rex'] + (['-S', args.host] if away else [])
    return run(cmd + list(parts))


def blocks(away):
    return json.loads(rex(away, 'api', 'call', 'session.list_blocks', json.dumps({'session_id':owned[away]})))['blocks']


def worker(*flags, expect=True):
    cmd = ['rex','do','live.lua', 'host='+args.host, 'base='+str(base), 'remote='+dest, 'label='+label, *flags]
    result = run(cmd, timeout=200, expect=expect)
    print(result.strip()[-900:], flush=True)
    return result


def digest(path):
    data = path.read_bytes()
    return f'{len(data)} ' + hashlib.sha256(data).hexdigest()


def plain():
    source = base / 'plain'
    source.mkdir()
    for name, data in [("nested/it's a note.txt", b'rex\n'), ('binary', os.urandom(4096))]:
        path = source/name
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(data)
    (source/'.env').write_text('dummy')
    (source/'node_modules').mkdir()
    (source/'node_modules/unused').touch()
    link = source/'outside'
    link.symlink_to(base.parent)
    worker('plain=true', expect=False)
    link.unlink()
    worker('plain=true')
    for name in ["nested/it's a note.txt", 'binary']:
        q = shlex.quote(name)
        actual = remote(f'cd {dest}/plain; echo $(wc -c < {q}) $(sha256sum < {q} | cut -d" " -f1)')
        assert digest(source/name) == actual
        print('Sent',name,actual)
    remote(f'cd {dest}/plain; test ! -e .env; test ! -e node_modules; echo edited >> "nested/it\x27s a note.txt"')
    worker('plain=true','pull=true')
    returned = base/'returned'
    note = returned/"nested/it's a note.txt"
    assert note.read_bytes() == b'rex\nedited\n'
    assert digest(returned/'binary') == digest(source/'binary')
    assert len(list(returned.rglob('*'))) == 3
    print('Returned',digest(note))
    (returned/'sentinel').write_text('protected')
    worker('plain=true','pull=true',expect=False)
    assert (returned/'sentinel').read_text() == 'protected'


def git_trial():
    root = base/'app'
    cwd = root/'pkg'
    cwd.mkdir(parents=True)
    def git(*parts):
        return run(['git', *parts],cwd=root).strip()
    git('init','-q','-b','main')
    (root/'.gitignore').write_text('ignored.log\n')
    (root/'deleted').touch()
    (cwd/'note').write_text('base')
    git('add','-A')
    git('commit','-qm','chore: initialize disposable transfer workspace')
    head = git('rev-parse','HEAD')
    (root/'deleted').unlink()
    (root/'ignored.log').touch()
    (cwd/'note').write_text('staged')
    git('add','pkg/note')
    (cwd/'note').write_text('unstaged')
    (cwd/'extra').write_text(label)
    index = git('write-tree')
    flags = ['--offline','--no-context-files','--no-extensions','--no-tools','--no-mcp','--no-approve','--no-skills','--no-prompt-templates','--session-dir',str(base/'sessions')]
    if args.one_request:
        run(['pi',*flags,'--print','Reply only with '+label], cwd=cwd, timeout=90)
        transcript, = (base/'sessions').glob('*.jsonl')
    else:
        transcript = base/'sessions'/'offline.jsonl'
        now = datetime.now(timezone.utc).isoformat()
        rows = [dict(type='session',version=3,id=str(uuid.uuid4()),timestamp=now,cwd=str(cwd)),dict(type='message',id='abcd0123',parentId=None,timestamp=now,message=dict(role='user',content=label,timestamp=int(time.time()*1000)))]
        transcript.write_text(''.join(json.dumps(row)+'\n' for row in rows))
    assert label in transcript.read_text()
    pane = json.loads(rex(False,'run','--session',owned[False],'--focus=false','--cwd',str(cwd),'--json','--','pi',*flags,'-e',str(base/'index.ts'),'--session',str(transcript)))['block_ids'][0]
    side = Path(os.environ.get('XDG_STATE_HOME', Path.home()/'.local/state'))/'pi-rex/blocks'/(pane.removeprefix('block:')+'.json')
    for _ in range(40):
        if side.exists(): break
        time.sleep(.5)
    assert side.exists(), 'No Pi sidecar in trial pane '+pane
    send = ('block_id='+pane,'keep_source=true')
    worker(*send,'cancel=true','root='+dest+'/app')
    assert not list((base/'journal').glob('*.json'))
    remote(f'test ! -e {dest}/app')
    worker(*send,'interrupt=true',expect=False)
    assert 'Resuming transfer' in worker(*send)
    assert git('write-tree') == index and not git('for-each-ref','refs/pi-transfer')
    assert any(item['block_id']==pane for item in blocks(False))
    j, = (base/'journal').glob('*.json')
    record = json.loads(j.read_text())
    launched = record['outputs']['start_agent']
    assert launched['session_id']==owned[True]
    block = launched['block_id']
    worker('discovery=true','block_id='+block)
    print('Remote fork', launched, 'transcript', record['outputs']['quiesce']['transcript_sha256'])
    remote(f'''cd {dest}/app
    test "$(git rev-parse HEAD)" = {head}
    test "$(git branch --show-current)" = main
    git diff --cached --quiet
    test ! -e deleted && test ! -e ignored.log
    test "$(cat pkg/note)" = unstaged
    test "$(cat pkg/extra)" = {label}
    test -z "$(git for-each-ref refs/pi-transfer)"
    grep -q {label} {dest}/sessions/*.jsonl
    printf remote > pkg/note''')
    pull = ('block_id='+block,'pull=true')
    preview = worker(*pull,'root='+str(root),'cancel=true')
    assert 'Alternate folder:' in preview
    assert git('write-tree')==index
    worker(*pull,'root='+str(base/'back'))
    assert (base/'back/pkg/note').read_text()=='remote'
    assert not any(item['block_id']==block for item in blocks(True))
    second, = [p for p in (base/'journal').glob('*.json') if p!=j]
    result=json.loads(second.read_text())['outputs']
    assert result['start_agent']['session_id']==owned[False] and result['handover']['closed']
    assert any(item['block_id']==result['start_agent']['block_id'] for item in blocks(False))
    print('Local fork',result['start_agent'],'transcript',result['quiesce']['transcript_sha256'])
    assert any(label in p.read_text() and 'rex-transfer' in p.read_text() for p in (base/'sessions').glob('*.jsonl') if p!=transcript)


def home_trial():
    # Keep the real guest home as cwd but put every trial file in its owned root.
    guest_home = str(Path(dest).parent)
    trial = base / 'home.jsonl'
    now = datetime.now(timezone.utc).isoformat()
    rows = [
        dict(type='session', version=3, id=str(uuid.uuid4()), timestamp=now, cwd=guest_home),
        dict(type='message', id='abd10123', parentId=None, timestamp=now,
             message=dict(role='user', content=label, timestamp=int(time.time()*1000)))
    ]
    trial.write_text(''.join(json.dumps(row)+'\n' for row in rows))
    run(['scp','-q','-oBatchMode=yes',str(trial),'agent@'+args.host+':'+dest+'/home.jsonl'])
    flags = ['--offline','--no-context-files','--no-extensions','--no-tools','--no-mcp',
             '--no-approve','--no-skills','--no-prompt-templates','--session-dir',dest+'/sessions']
    pane = json.loads(rex(True,'run','--session',owned[True],'--focus=false','--keep-open','--shell=none','--cwd',guest_home,
                          '--json','--',remote('command -v pi'),*flags,'-e',dest+'/index.ts','--session',dest+'/home.jsonl'))['block_ids'][0]
    for _ in range(15):
        if remote(f'if test -f "$HOME/.local/state/pi-rex/blocks/{pane.removeprefix("block:")}.json"; then echo yes; fi'):
            break
        time.sleep(.5)
    else:
        screen = rex(True, 'capture', '--session', owned[True], '--block', pane, '--trim')
        problems = [s for s in screen.splitlines() if 'error' in s.lower() or 'not found' in s.lower() or 'failed' in s.lower() or 'invalid' in s.lower()]
        raise RuntimeError(f'No passive Pi sidecar on guest: {problems[:2]}')
    folder = base / 'Rex Imports' / label
    if not args.home_only:
        checkout = base / 'existing'
        run(['git','clone','-q','--no-local',str(base/'app'),str(checkout)])
        (checkout/'PLAN.md').write_text('local only')
        output = worker('block_id='+pane,'pull=true','keep_source=true',
                        'project=~/'+label+'/app','root='+str(checkout))
        assert 'Keep untracked: PLAN.md' in output
        assert (checkout/'PLAN.md').read_text() == 'local only'
        assert (checkout/'pkg/note').read_text() == 'remote'
    opts = ('block_id='+pane,'pull=true','conversation=true','root='+str(folder))
    worker(*opts,'cancel=true')
    assert not folder.exists()
    worker(*opts)
    assert folder.is_dir() and not list(folder.iterdir())
    assert any('No project files moved' in path.read_text() and label in path.read_text()
               for path in (base/'sessions').glob('*.jsonl'))
    assert not any(item['block_id']==pane for item in blocks(True))


if not __debug__:
    raise SystemExit('Run with assertions enabled')
endpoint = next(h['host'] for h in json.loads(run(['rex','hosts','--json']))['hosts'] if h['host']['label']==args.host)
assert endpoint['endpoints']==['ssh://agent@'+args.host]
dest = remote('printf %s "$HOME"')+'/'+label
assert dest == '/home/agent/'+label
base.mkdir(mode=0o700)
(base/'owner').write_text(label)
created = False
try:
    remote(f'mkdir -m 700 {dest}; echo {label} > {dest}/owner; mkdir {dest}/sessions')
    created = True
    (base/'sessions').mkdir()
    shutil.copyfile('../../../pi/record.ts',base/'index.ts')
    run(['scp','-q','-oBatchMode=yes',str(base/'index.ts'),'agent@'+args.host+':'+dest+'/index.ts'])
    for away, directory in [(False,str(base)),(True,dest)]:
        data=json.loads(rex(away,'session','new',label,'--json','--cwd',directory,'--','sleep','900'))
        owned[away]=data['session_id']
        print('Created', owned[away],[(b['window_id'],b['block_id']) for b in blocks(away)], flush=True)
    if not args.home_only:
        plain()
        git_trial()
    home_trial()
    print('PASS',label)
finally:
    for away,sid in owned.items():
        listing=json.loads(rex(away,'api','call','session.list'))['sessions']
        assert any(row['session_id']==sid and row.get('label')==label for row in listing), f'Check ownership of {sid}'
        rex(away,'kill',sid)
        assert sid not in rex(away,'api','call','session.list')
    if created:
        remote(f'test "$(cat {dest}/owner)" = {label}; test ! -L {dest}; rm -rf -- {dest}; test ! -e {dest}')
    assert not base.is_symlink() and (base/'owner').read_text()==label
    shutil.rmtree(base)
    print('Cleaned',label)
