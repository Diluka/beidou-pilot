"""工作台新实例启动的离线 Docker 合同，不运行 Docker 或游戏。"""
import fcntl
import json
from pathlib import Path
import shutil
import sys

from .test_workbench_build import WorkbenchFixture


DOCKER = r'''
import json, os, subprocess, sys
from pathlib import Path
p = Path(os.environ['BUILD_DOCKER_STATE'])
s = json.loads(p.read_text())
a = sys.argv[1:]
s['calls'].append(a)
p.write_text(json.dumps(s))
if a[0] == 'ps':
    print('server' if any('com.docker.compose.service=' in x for x in a) else ('client' if s.get('client') and not any('beidou.character.id=' in x for x in a) else ''))
elif a[0] == 'inspect':
    obj = s['server'] if a[1] == 'server' else s['client']
    print(obj['Id'] if '--format' in a else json.dumps([obj]))
elif a[:2] == ['image', 'inspect']:
    image = s['images'].get(a[2])
    if not image: sys.exit(1)
    print(image['Id'] if '--format' in a else json.dumps([image]))
elif a[0] == 'run' and 'cat' in a:
    print('{}')
elif a[0] == 'run' and '--entrypoint' in a:
    index = a.index('beidou_pilot.profile')
    profile = Path(os.environ['WB']) / a[index + 1].removeprefix('/work/')
    result = subprocess.run([sys.executable, '-m', 'beidou_pilot.profile', str(profile), *a[index + 2:]], capture_output=True, text=True)
    print(result.stdout, end='')
    print(result.stderr, end='', file=sys.stderr)
    sys.exit(result.returncode)
elif a[0] == 'run' and '-d' in a:
    labels = dict(x.split('=', 1) for x in [a[i+1] for i, v in enumerate(a[:-1]) if v == '--label'])
    env = [a[i+1] for i, v in enumerate(a[:-1]) if v == '--env']
    root = Path(labels['beidou.client.root'])
    (root / 'state').mkdir(parents=True)
    (root / 'state/container.json').write_text('{}')
    s['client'] = {'Id':'client', 'Image':a[-1], 'State':{'Running':True}, 'Config':{'User':'1000:1000', 'Env':env, 'Labels':labels}, 'HostConfig':{'Privileged':False, 'NetworkMode':'fixture_game', 'PortBindings':{}}}
    p.write_text(json.dumps(s))
elif a[0] == 'compose':
    keys = ['CLIENT_ROOT', 'BEIDOU_CACHE_DIR_HOST', 'CLIENT_RUNTIME_ROOT', 'BEIDOU_WINEPREFIX_HOST', 'WORKBENCH_ROOT', 'CLIENT_IMAGE', 'CLIENT_IMAGE_ID', 'TARGET_CONTAINER_ID', 'TARGET_NETWORK', 'TARGET_IP', 'MAPLE_LOGIN_MODE', 'CHARACTER_ID', 'WORLD_ID', 'MAPLE_INSTANCE']
    values = {key: os.environ[key] for key in keys}
    s['compose_env'] = values
    root = Path(values['CLIENT_ROOT'])
    (root / 'state').mkdir(parents=True)
    (root / 'state/container.json').write_text('{}')
    labels = {'beidou.workbench': values['WORKBENCH_ROOT'], 'beidou.client.root': str(root), 'beidou.client.instance': values['MAPLE_INSTANCE'], 'beidou.task': 'client-v17-maintained', 'beidou.backend': 'beidou', 'beidou.character.id': values['CHARACTER_ID']}
    image = s['images'][values['CLIENT_IMAGE']]
    labels.update(image['Config']['Labels'])
    s['client'] = {'Id': 'client', 'Image': image['Id'], 'State': {'Running': True}, 'Config': {'User': '1000:1000', 'Env': ['CLIENT_ROOT=' + values['CLIENT_RUNTIME_ROOT'], 'RUN_ID=' + os.environ['RUN_ID']], 'Labels': labels}, 'HostConfig': {'Privileged': False, 'NetworkMode': 'fixture_game', 'PortBindings': {}}}
    p.write_text(json.dumps(s))
elif a[0] == 'stop':
    if s.get('stop_command'):
        queue = Path(os.environ['WB']) / 'bot/queue'
        queue.mkdir(parents=True, exist_ok=True)
        (queue / 'slot8.processing').write_text(s['stop_command'])
    s['client']['State'] = {'Running': False, 'Pid': 0, 'ExitCode': 0, 'FinishedAt': '2026-11-28T00:00:00Z'}
    p.write_text(json.dumps(s))
elif a[0] == 'logs':
    print('{"event":"closed","reason":"sigterm"}')
elif a[0] == 'rm':
    s['client'] = None
    p.write_text(json.dumps(s))
elif a[0] == 'exec':
    root = Path(s['client']['Config']['Labels']['beidou.client.root'])
    if not (root / 'state/container.json').is_file():
        print('runtime not ready', file=sys.stderr)
        sys.exit(8)
    if '--cancel-exec' in a:
        (root/'cancelled').touch()
        sys.exit(0)
    if s.get('interrupt') in a:
        import time, signal
        os.kill(int(os.environ['WB_PARENT']), signal.SIGTERM)
        until = time.monotonic()+3
        while not (root/'cancelled').exists() and time.monotonic()<until:
            time.sleep(.01)
        sys.exit(2)
    if 'inspect' in a and 'stage' in a:
        assert 'stall' in s
        stage = {'stage':'CHARACTER_SELECT','running':True,'instance_id':'gui','client':{'run_id':root.name},'unavailable':[],
                 'login':{'request_pending':False,'transition_pending':False,'selected_index':0,
                          'characters_available':True,'characters':[{'index':0,'id':42}]},
                 'windows':[{'vtables':['0xaf6e3c']},
                            {'vtables':['0xaf6d90'],'address':'0xabc','buttons':[{'control_id':1000,'enabled':True}]}]}
        stage.update(s.get('changed',{}))
        print(json.dumps({'ok':True,'data':stage}))
        sys.exit(0)
    if 'open' in a and s.get('stall'):
        s['stall'] -= 1
        p.write_text(json.dumps(s))
        if s.get('remote'):
            remote = Path(os.environ['WB']) / 'bot/remote-input'
            remote.parent.mkdir(exist_ok=True)
            remote.write_text('1')
        attempt = {'run_id':root.name,'instance_id':'gui','character_id':42,'selected_index':0,'window':'0xabc'}
        selection = {'status':s.get('status','dispatched'),'stalled':s.get('idle',True)}
        print(json.dumps({'ok':False,'error':{'code':'open_character_result_unknown',
              'details':{'selection':selection,'character_attempt':attempt}}}))
        sys.exit(2)
    print('{}')
else:
    print('unexpected operation '+repr(a), file=sys.stderr)
    sys.exit(99)
'''


class WorkbenchLoginStartContract(WorkbenchFixture):

    def prepare(self, cid=False, env='dev'):
        helper = 'cli/beidou_pilot/workflow_restart.py'
        shutil.copyfile(Path(__file__).resolve().parents[2] / helper, self.repository / helper)
        if env != 'dev':
            self.role = env + '/fixture'
            self.workbench = self.private_root / self.role
            self.workbench.mkdir(parents=True)
        data = self.directory / 'data'
        data.mkdir()
        gui = self.directory / 'gui'
        gui.mkdir()
        (self.config / 'resources.json').write_text(json.dumps({'game_data': str(data), 'gui_client': str(gui)}))
        account = {'username': 'fixture-secret-user', 'password': 'fixture-secret-password'}
        if cid:
            account['character_id'] = 42
        path = self.workbench / 'config.yml'
        path.write_text(json.dumps({'account': account}))
        path.chmod(0o600)
        image_id = 'sha256:' + '1' * 64
        project = 'fixture-' + env
        (self.config / (env + '.server.json')).write_text(json.dumps({'project': project, 'service': 'beidou-server-all'}))
        labels = {'beidou.workbench.environment': 'dev'} if env == 'dev' else {}
        network = project + '_default' if env == 'dev' else 'bridge'
        state = json.loads(self.state_path.read_text())
        state.update(server={'Id': 'server', 'Image': image_id, 'State': {'Running': True},
            'Config': {'Labels': labels},
            'HostConfig': {'NetworkMode': network, 'PortBindings': {}},
            'NetworkSettings': {'Networks': {network: {'IPAddress': '172.20.0.2'}}}})
        state['images'][f'local/beidou-pilot-beidou:{self.revision}'] = {'Id': 'gui-image', 'Config': {'Labels': {'org.opencontainers.image.revision': self.revision, 'beidou.backend': 'beidou', 'beidou.workbench.config': '1'}}}
        self.state_path.write_text(json.dumps(state))
        docker = self.directory / 'bin/docker'
        docker.write_text(f'#!{sys.executable}\n' + DOCKER)
        docker.chmod(0o700)
        self.environment['WB'] = str(self.workbench)
        # 仅夹具中替换宿主设备边界；不影响生产脚本的设备检查。
        self.entry.write_text(self.entry.read_text().replace('[ -c /dev/dri/renderD128 ]', 'true')
                              .replace('$(stat -c %g /dev/dri/renderD128)', '1000'))

    def prepare_gui(self, cid=False, env='dev'):
        self.prepare(cid=cid, env=env)

    def test_login_starts_account_instance_without_exposing_credentials(self):
        self.prepare()
        result = self.invoke('login', '--accept-terms', '--gender', 'female')
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        state = json.loads(self.state_path.read_text())
        calls = state['calls']
        profile = next(c for c in calls if c[0] == 'run' and '--entrypoint' in c)
        tag = f'local/beidou-pilot-beidou:{self.revision}'
        self.assertEqual(tag, profile[profile.index('python3') + 1])
        self.assertEqual(tag, state['compose_env']['CLIENT_IMAGE'])
        self.assertEqual('gui-image', state['compose_env']['CLIENT_IMAGE_ID'])
        self.assertEqual(['--mode', 'account'], profile[-2:])
        client = state['client']
        self.assertEqual('account', state['compose_env']['MAPLE_LOGIN_MODE'])
        self.assertEqual('0', state['compose_env']['WORLD_ID'])
        self.assertEqual(str(self.workbench / 'cache'), state['compose_env']['BEIDOU_CACHE_DIR_HOST'])
        self.assertEqual(str(self.workbench / 'runtime/default/prefix'),
                         state['compose_env']['BEIDOU_WINEPREFIX_HOST'])
        self.assertEqual('', state['compose_env']['CHARACTER_ID'])
        self.assertEqual(str(self.workbench), client['Config']['Labels']['beidou.workbench'])
        self.assertEqual('default', client['Config']['Labels']['beidou.client.instance'])
        self.assertEqual('', client['Config']['Labels']['beidou.character.id'])
        execution = next(c for c in calls if c[0] == 'exec')
        self.assertEqual(['beidou-pilot', '--json', 'login', '--timeout', '90', '--accept-terms', '--gender', 'female'],
                         execution[execution.index('beidou-pilot'):])
        record = json.loads((self.workbench / 'runtime/default/host.json').read_text())
        self.assertEqual(('client', 'gui-image', 'server'), (record['container_id'], record['image'], record['target_container_id']))
        for secret in ('fixture-secret-user', 'fixture-secret-password'):
            self.assertNotIn(secret, json.dumps(calls) + result.stdout + result.stderr)

    def test_open_still_uses_character_profile(self):
        self.prepare(cid=True)
        result = self.invoke('open')
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        state = json.loads(self.state_path.read_text())
        profile = next(c for c in state['calls'] if c[0] == 'run' and '--entrypoint' in c)
        self.assertNotIn('--mode', profile)
        self.assertEqual('character', state['compose_env']['MAPLE_LOGIN_MODE'])
        self.assertEqual('0', state['compose_env']['WORLD_ID'])
        self.assertEqual('42', state['compose_env']['CHARACTER_ID'])
        self.assertEqual('42', state['client']['Config']['Labels']['beidou.character.id'])
        execution = next(c for c in state['calls'] if c[0] == 'exec')
        self.assertIn('open', execution)

    def stall(self, count, **overrides):
        state = json.loads(self.state_path.read_text())
        state.update(stall=count, **overrides)
        self.state_path.write_text(json.dumps(state))

    def test_fresh_open_replaces_one_confirmed_stalled_client_despite_remote_input(self):
        self.prepare(cid=True)
        self.stall(1, remote=True)
        result = self.invoke('open')
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn('character_login_recovery', result.stderr)
        calls = json.loads(self.state_path.read_text())['calls']
        phases = [c[0] for c in calls if c[0] in ('compose','stop','rm','exec')]
        self.assertEqual(phases, ['compose','exec','exec','stop','rm','compose','exec'])
        opens = [c for c in calls if c[0]=='exec' and 'open' in c]
        self.assertNotEqual(opens[0][opens[0].index('--account')+1], opens[1][opens[1].index('--account')+1])

    def test_interrupt_new_open_forwards_cancellation_without_replacement(self):
        self.prepare(cid=True)
        self.entry.write_text(self.entry.read_text().replace('umask 077', 'umask 077\nexport WB_PARENT=$$'))
        for phase in ('open', 'inspect'):
            with self.subTest(phase=phase):
                self.stall(1, interrupt=phase)
                before = len(json.loads(self.state_path.read_text())['calls'])
                result = self.invoke('open')
                self.assertEqual(result.returncode, 130, result.stderr)
                self.assertEqual(json.loads(result.stdout)['error']['code'], 'interrupted')
                calls = json.loads(self.state_path.read_text())['calls'][before:]
                self.assertTrue(any('--cancel-exec' in call for call in calls))
                self.assertFalse(any(call[0] in ('stop', 'rm') for call in calls))
                self.assertEqual(self.invoke('close').returncode, 0)

    def test_rebuild_stops_after_one_recovery_and_existing_open_never_restarts(self):
        self.prepare(cid=True)
        self.stall(3)
        result = self.invoke('rebuild','--ref',self.revision)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(json.loads(result.stdout)['command'], 'rebuild')
        self.assertEqual(result.stderr.count('character_login_recovery'), 1)
        again = self.invoke('open')
        self.assertEqual(again.returncode, 2)
        calls = json.loads(self.state_path.read_text())['calls']
        self.assertEqual([c[0] for c in calls if c[0] in ('compose','stop','rm')], ['compose','stop','rm','compose'])

    def test_recovery_never_closes_changed_or_unconfirmed_client(self):
        self.prepare(cid=True)
        for case in ({'idle':False}, {'status':'unknown'}, {'changed':{'stage':'IN_GAME'}},
                     {'changed':{'login':{'request_pending':True}}}, {'changed':{'instance_id':'other'}},
                     {'changed':{'windows':[]}}):
            with self.subTest(case=case):
                self.stall(1, idle=case.get('idle',True), status=case.get('status','dispatched'),
                           changed=case.get('changed',{}))
                result = self.invoke('open')
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertNotIn('character_login_recovery', result.stderr)
                self.assertEqual(json.loads(result.stdout)['error']['code'], 'open_character_result_unknown')
                self.assertTrue(json.loads(self.state_path.read_text())['client']['State']['Running'])
                self.assertEqual(self.invoke('close').returncode, 0)

    def test_missing_password_uses_default_in_runtime_snapshot(self):
        self.prepare()
        account_path = self.workbench / 'config.yml'
        account = json.loads(account_path.read_text())
        del account['account']['password']
        account_path.write_text(json.dumps(account))

        result = self.invoke('login', '--accept-terms')
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        record = json.loads((self.workbench / 'runtime/default/host.json').read_text())
        snapshot = self.workbench / 'runtime/default' / record['run_id'] / 'account.json'
        self.assertEqual(0o600, snapshot.stat().st_mode & 0o777)
        self.assertEqual({'username': 'fixture-secret-user', 'password': '123456'}, json.loads(snapshot.read_text()))
        self.assertNotIn('password', json.loads(account_path.read_text())['account'])
        self.assertEqual((0, 0), (record['world'], record['channel']))

    def test_rebuild_keeps_running_instance_when_target_bridge_ci_fails(self):
        self.prepare(cid=True)
        opened = self.invoke('open')
        self.assertEqual(0, opened.returncode, opened.stderr + opened.stdout)
        record = self.workbench / 'runtime/default/host.json'
        original = record.read_bytes()
        calls_before = len(json.loads(self.state_path.read_text())['calls'])
        self.git('commit', '--allow-empty', '-m', 'target with no local image')
        self.github([[{'databaseId': 456, 'status': 'completed', 'conclusion': 'failure',
                       'url': 'https://github.com/example/repo/actions/runs/456'}]])

        failed = self.invoke('rebuild', '--ref', 'main')
        self.assertEqual(2, failed.returncode, failed.stderr + failed.stdout)
        self.assertEqual('bridge_ci_failed', json.loads(failed.stdout)['error']['code'])
        self.assertEqual(original, record.read_bytes())
        state = json.loads(self.state_path.read_text())
        self.assertTrue(state['client']['State']['Running'])
        self.assertFalse(any(call[0] in ('stop', 'rm', 'compose') for call in state['calls'][calls_before:]))

    def test_reuse_image_follows_rebuilt_tag_for_current_and_last_run_without_resolving_ref(self):
        self.prepare(cid=True)
        tag = f'local/beidou-pilot-beidou:{self.revision}'
        opened = self.invoke('open')
        self.assertEqual(0, opened.returncode, opened.stderr + opened.stdout)
        record = self.workbench / 'runtime/default/host.json'
        first_run = json.loads(record.read_text())['run_id']
        count = len(json.loads(self.state_path.read_text())['calls'])

        failed = self.invoke('rebuild', '--ref', 'missing-ref')
        self.assertNotEqual(0, failed.returncode)
        self.assertEqual(first_run, json.loads(record.read_text())['run_id'])
        calls = json.loads(self.state_path.read_text())['calls'][count:]
        self.assertFalse(any(call[0] in ('stop', 'rm', 'compose') for call in calls))

        state = json.loads(self.state_path.read_text())
        state['images'][tag]['Id'] = 'rebuilt-image'
        self.state_path.write_text(json.dumps(state))
        restarted = self.invoke('rebuild', '--ref', 'missing-ref', '--reuse-image', '--skip-ci')
        self.assertEqual(0, restarted.returncode, restarted.stderr + restarted.stdout)
        data = json.loads(restarted.stdout)['data']
        self.assertEqual(self.revision, data['source_revision'])
        self.assertEqual({'client_image'}, set(data['preparation']))
        self.assertEqual('workbench', data['preparation']['client_image']['source'])
        self.assertEqual(tag, data['preparation']['client_image']['tag'])
        self.assertEqual('rebuilt-image', json.loads(record.read_text())['image'])
        self.assertFalse(data['previous_instance']['matches_prepared_image'])
        self.assertNotEqual(first_run, json.loads(record.read_text())['run_id'])
        calls = json.loads(self.state_path.read_text())['calls'][count:]
        self.assertEqual([['image', 'inspect', tag]], [call for call in calls if call[0] == 'image'])
        self.assertFalse(any(call[0] == 'build' for call in calls))

        closed = self.invoke('close')
        self.assertEqual(0, closed.returncode, closed.stderr + closed.stdout)
        state = json.loads(self.state_path.read_text())
        state['images'][tag]['Id'] = 'recreated-image'
        self.state_path.write_text(json.dumps(state))
        reopened = self.invoke('open', '--ref', 'missing-ref', '--reuse-image')
        self.assertEqual(0, reopened.returncode, reopened.stderr + reopened.stdout)
        self.assertEqual('recreated-image', json.loads(record.read_text())['image'])

    def test_if_run_only_applies_to_an_exact_restart(self):
        run = '20270101T010203.123456789Z'
        for args in (('open', '--reuse-image', '--if-run', run), ('rebuild', '--if-run', run),
                     ('rebuild', '--reuse-image', '--if-run', '../other')):
            with self.subTest(args=args):
                self.assertEqual(json.loads(self.invoke(*args).stdout)['error']['code'], 'usage')
        self.assertFalse(json.loads(self.state_path.read_text())['calls'])

    def test_workflow_restart_consumes_only_the_running_clients_request(self):
        self.prepare(cid=True)
        self.assertEqual(self.invoke('open').returncode, 0)
        record = self.workbench / 'runtime/default/host.json'
        original = json.loads(record.read_text())
        run = original['run_id']
        request = record.parent / run / 'state/workflow-restart.request'
        request.write_text(run + '\n')
        args = ('rebuild', '--reuse-image', '--if-run', run)
        with (record.parent / 'lifecycle.lock').open() as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertEqual(json.loads(self.invoke(*args).stdout)['error']['code'], 'lifecycle_busy')
            self.assertTrue(request.exists())
        result = self.invoke(*args, '--ref', 'main')
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertFalse(request.exists())
        current = json.loads(record.read_text())
        self.assertNotEqual(run, current['run_id'])
        self.assertEqual(current['image'], original['image'])
        self.assertFalse((record.parent / current['run_id'] / 'state/workflow-restart.request').exists())
        request.write_text(run + '\n')  # 旧通知迟到，不能再关新端。
        self.assertNotEqual(self.invoke(*args).returncode, 0)
        self.assertEqual(current, json.loads(record.read_text()))
        self.assertEqual(self.invoke('close').returncode, 0)
        self.assertNotEqual(self.invoke('rebuild', '--reuse-image', '--if-run', current['run_id']).returncode, 0)
        calls = json.loads(self.state_path.read_text())['calls']
        self.assertEqual([a[0] for a in calls if a[0] in ('stop', 'compose', 'build')],
                         ['compose', 'stop', 'compose', 'stop'])

    def prepare_workflow_hunt(self):
        self.prepare(cid=True)
        config = self.workbench / 'config.yml'
        config.write_text(json.dumps(json.loads(config.read_text()) | {'bot': {'management': ['hunt']}}))
        self.assertEqual(self.invoke('open').returncode, 0)
        record = self.workbench / 'runtime/default/host.json'
        run = json.loads(record.read_text())['run_id']
        hunt = {'character_id': 42, 'request_id': 'd' * 32, 'map_id': 100, 'avoid_damage': False,
                'management': f'hunt:0:{config.stat().st_mtime_ns:016x}'}
        old = record.parent / run / 'state'
        (old / 'workflow-restart.request').write_text(run + '\n')
        (old / 'workflow-hunt.json').write_text(json.dumps({'run_id': run, 'session': 'a' * 32, 'restart_hunt': hunt}))
        return record, run, hunt

    def test_stop_reaching_inbox_while_client_shuts_down_revokes_hunt(self):
        record, run, hunt = self.prepare_workflow_hunt()
        state = json.loads(self.state_path.read_text())
        state['stop_command'] = ('kind=stop\ncharacter_id=42\nsession_id=' + 'a' * 32 + '\nif_request_id='
                                 + hunt['request_id'] + '\n')
        self.state_path.write_text(json.dumps(state))
        result = self.invoke('rebuild', '--reuse-image', '--if-run', run)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        new = json.loads(record.read_text())['run_id']
        self.assertNotIn('resumed_hunt_request_id', json.loads(result.stdout)['data'])
        self.assertFalse((record.parent / new / 'workflow-resume.json').exists())

    def test_workflow_hunt_only_reaches_the_direct_successor(self):
        record, run, hunt = self.prepare_workflow_hunt()
        result = self.invoke('rebuild', '--reuse-image', '--if-run', run)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        new = json.loads(record.read_text())['run_id']
        data = json.loads(result.stdout)['data']
        self.assertEqual((data['run_id'], data['resumed_hunt_request_id']), (new, hunt['request_id']))
        self.assertEqual(json.loads((record.parent / new / 'workflow-resume.json').read_text()),
                         {'source_run_id': run, 'run_id': new, 'restart_hunt': hunt})
        self.assertEqual(self.invoke('rebuild', '--reuse-image').returncode, 0)
        self.assertFalse((record.parent / json.loads(record.read_text())['run_id'] / 'workflow-resume.json').exists())

    def test_workflow_restart_requires_exact_request_account_and_image(self):
        self.prepare(cid=True)
        self.assertEqual(self.invoke('open').returncode, 0)
        record = self.workbench / 'runtime/default/host.json'
        run = json.loads(record.read_text())['run_id']
        request = record.parent / run / 'state/workflow-restart.request'
        args = ('rebuild', '--reuse-image', '--if-run', run)
        for content in (None, 'other\n', run, run + '\n\n'):
            with self.subTest(content=content):
                if content is not None:
                    request.write_text(content)
                self.assertNotEqual(self.invoke(*args).returncode, 0)
        request.write_text(run + '\n')
        config = self.workbench / 'config.yml'
        original = config.read_text()
        changed = json.loads(original)
        changed['account']['character_id'] = 43
        config.write_text(json.dumps(changed))
        self.assertEqual(json.loads(self.invoke(*args).stdout)['error']['code'], 'account_identity_changed')
        config.write_text(original)
        state = json.loads(self.state_path.read_text())
        state['images'][state['compose_env']['CLIENT_IMAGE']]['Id'] = 'changed'
        self.state_path.write_text(json.dumps(state))
        self.assertNotEqual(self.invoke(*args).returncode, 0)
        state = json.loads(self.state_path.read_text())
        state['images'] = {}
        self.state_path.write_text(json.dumps(state))
        self.assertNotEqual(self.invoke(*args).returncode, 0)
        self.assertTrue(request.exists())
        calls = json.loads(self.state_path.read_text())['calls']
        self.assertEqual([a[0] for a in calls if a[0] in ('compose', 'stop', 'rm', 'build')], ['compose'])

    def test_reuse_image_falls_back_to_selected_ref_if_recorded_image_is_missing(self):
        self.prepare(cid=True)
        record = self.workbench / 'runtime/default/host.json'
        record.parent.mkdir(parents=True)
        record.write_text(json.dumps({'image': 'sha256:' + '2' * 64, 'source_revision': 'a' * 40,
                                      'run_id': '20261128T010203.123456789Z'}))
        opened = self.invoke('open', '--ref', self.revision, '--reuse-image')
        self.assertEqual(0, opened.returncode, opened.stderr + opened.stdout)
        calls = json.loads(self.state_path.read_text())['calls']
        self.assertIn(['image', 'inspect', 'local/beidou-pilot-beidou:' + 'a' * 40], calls)
        self.assertEqual('gui-image', json.loads(record.read_text())['image'])

    def test_gui_account_start_and_repeat_preserve_instance(self):
        self.prepare_gui()
        first = self.invoke('login', '--accept-terms', '--gender', 'female')
        self.assertEqual(0, first.returncode, first.stderr + first.stdout)
        state = json.loads(self.state_path.read_text())
        command = next(c for c in state['calls'] if c[0] == 'compose')
        self.assertEqual(str(self.repository / 'docker/compose.yaml'), command[command.index('-f') + 1])
        self.assertIn('--no-build', command)
        self.assertEqual('account', state['compose_env']['MAPLE_LOGIN_MODE'])
        self.assertEqual('fixture-dev_default', state['compose_env']['TARGET_NETWORK'])
        self.assertEqual('beidou-server-all', state['compose_env']['TARGET_IP'])
        self.assertEqual('', state['compose_env']['CHARACTER_ID'])
        self.assertEqual('client', json.loads((self.workbench / 'runtime/default/host.json').read_text())['container_id'])
        execution = [c for c in state['calls'] if c[0] == 'exec']
        self.assertEqual(1, len(execution))
        self.assertEqual(['beidou-pilot', '--json', 'login', '--timeout', '90', '--accept-terms', '--gender', 'female'], execution[0][execution[0].index('beidou-pilot'):])
        self.assertNotIn('fixture-secret-password', json.dumps(state['calls']) + first.stdout + first.stderr)
        count = len(state['calls'])
        repeat = self.invoke('login')
        self.assertEqual(0, repeat.returncode, repeat.stderr + repeat.stdout)
        after = json.loads(self.state_path.read_text())
        self.assertEqual(state['client'], after['client'])
        calls = after['calls'][count:]
        self.assertFalse(any(c[0] in ('run', 'compose', 'rm', 'stop') for c in calls))
        execution = [c for c in calls if c[0] == 'exec']
        self.assertEqual(1, len(execution))
        self.assertEqual(['beidou-pilot', '--json', 'login', '--timeout', '90'], execution[0][execution[0].index('beidou-pilot'):])

    def test_start_recovers_a_single_legacy_prefix_without_host_record(self):
        self.prepare_gui(cid=True)
        default = self.workbench / 'runtime/default'
        legacy = default / '20261128T010203.123456789Z/runtime/prefix'
        legacy.mkdir(parents=True)
        legacy.joinpath('system.reg').write_text('orphaned wine state')

        result = self.invoke('open')

        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        self.assertEqual('orphaned wine state', default.joinpath('prefix/system.reg').read_text())
        self.assertFalse(legacy.exists())

    def test_start_refuses_ambiguous_legacy_prefixes_without_host_record(self):
        self.prepare_gui(cid=True)
        default = self.workbench / 'runtime/default'
        for run_id in ('20261128T010203.123456789Z', '20261128T020304.123456789Z'):
            legacy = default / run_id / 'runtime/prefix'
            legacy.mkdir(parents=True)
            legacy.joinpath('system.reg').write_text(run_id)

        result = self.invoke('open')

        self.assertNotEqual(0, result.returncode)
        self.assertEqual('runtime_state_invalid', json.loads(result.stdout)['error']['code'])
        self.assertFalse(default.joinpath('prefix').exists())
        self.assertIsNone(json.loads(self.state_path.read_text()).get('client'))

    def test_start_migrates_the_previous_run_prefix_to_the_role_instance(self):
        self.prepare_gui(cid=True)
        default = self.workbench / 'runtime/default'
        legacy = default / '20261128T010203.123456789Z/runtime/prefix'
        legacy.mkdir(parents=True)
        (legacy / 'system.reg').write_text('persistent wine state')
        default.joinpath('host.json').write_text(json.dumps({
            'container_id': 'old-client', 'image': 'old-image',
            'run_id': '20261128T010203.123456789Z'}))

        result = self.invoke('open')

        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        stable = default / 'prefix'
        self.assertEqual('persistent wine state', stable.joinpath('system.reg').read_text())
        self.assertFalse(legacy.exists())
        self.assertEqual(str(stable),
                         json.loads(self.state_path.read_text())['compose_env']['BEIDOU_WINEPREFIX_HOST'])
        compose = (Path(__file__).resolve().parents[2] / 'docker/compose.yaml').read_text()
        self.assertIn('source: ${BEIDOU_WINEPREFIX_HOST:', compose)
        self.assertIn('target: ${CLIENT_RUNTIME_ROOT:', compose)

    def test_close_migrates_an_active_legacy_prefix_before_removing_container(self):
        self.prepare_gui(cid=True)
        opened = self.invoke('open')
        self.assertEqual(0, opened.returncode, opened.stderr + opened.stdout)
        state = json.loads(self.state_path.read_text())
        run_root = Path(state['client']['Config']['Labels']['beidou.client.root'])
        stable = self.workbench / 'runtime/default/prefix'
        stable.rmdir()
        legacy = run_root / 'runtime/prefix'
        legacy.mkdir(parents=True)
        legacy.joinpath('system.reg').write_text('active legacy state')

        closed = self.invoke('close')

        self.assertEqual(0, closed.returncode, closed.stderr + closed.stdout)
        self.assertEqual('active legacy state', stable.joinpath('system.reg').read_text())
        self.assertFalse(legacy.exists())
        self.assertIsNone(json.loads(self.state_path.read_text())['client'])

    def test_restart_uses_stopped_container_root_when_host_record_is_missing(self):
        self.prepare_gui(cid=True)
        opened = self.invoke('open')
        self.assertEqual(0, opened.returncode, opened.stderr + opened.stdout)
        state = json.loads(self.state_path.read_text())
        run_root = Path(state['client']['Config']['Labels']['beidou.client.root'])
        state['client']['State'] = {
            'Running': False, 'Pid': 0, 'ExitCode': 0, 'FinishedAt': '2026-11-28T00:00:00Z'}
        self.state_path.write_text(json.dumps(state))
        self.workbench.joinpath('runtime/default/host.json').unlink()
        stable = self.workbench / 'runtime/default/prefix'
        stable.rmdir()
        legacy = run_root / 'runtime/prefix'
        legacy.mkdir(parents=True)
        legacy.joinpath('system.reg').write_text('stopped container state')

        restarted = self.invoke('open')

        self.assertEqual(0, restarted.returncode, restarted.stderr + restarted.stdout)
        self.assertEqual('stopped container state', stable.joinpath('system.reg').read_text())
        self.assertFalse(legacy.exists())

    def test_live_gui_uses_host_gateway_and_does_not_require_game_network(self):
        self.prepare_gui(env='live')
        result = self.command('live/fixture', 'login')
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        state = json.loads(self.state_path.read_text())
        self.assertEqual('bridge', state['compose_env']['TARGET_NETWORK'])
        self.assertEqual('host.docker.internal', state['compose_env']['TARGET_IP'])
        target = json.loads((self.workbench / 'runtime/default/host.json').read_text())['target']
        self.assertEqual('bridge', target['network'])
        compose = (Path(__file__).resolve().parents[2] / 'docker/compose.yaml').read_text()
        self.assertIn('network_mode: ${TARGET_NETWORK:', compose)
        self.assertNotIn('external: true', compose)

    def test_gui_start_without_options_only_observes(self):
        self.prepare_gui()
        result = self.invoke('login')
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        calls = json.loads(self.state_path.read_text())['calls']
        execution = [c for c in calls if c[0] == 'exec']
        self.assertEqual(1, len(execution))
        self.assertEqual(['beidou-pilot', '--json', 'login', '--timeout', '90'], execution[0][execution[0].index('beidou-pilot'):])

    def test_gui_start_gender_only_does_not_infer_consent(self):
        self.prepare_gui()
        result = self.invoke('login', '--gender', 'male')
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        calls = json.loads(self.state_path.read_text())['calls']
        execution = [c for c in calls if c[0] == 'exec']
        self.assertEqual(1, len(execution))
        self.assertEqual(['beidou-pilot', '--json', 'login', '--timeout', '90', '--gender', 'male'], execution[0][execution[0].index('beidou-pilot'):])

    def test_gui_open_passes_character_identity_to_compose(self):
        self.prepare_gui(cid=True)
        result = self.invoke('open')
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        state = json.loads(self.state_path.read_text())
        self.assertEqual('character', state['compose_env']['MAPLE_LOGIN_MODE'])
        self.assertEqual('42', state['compose_env']['CHARACTER_ID'])
        compose = (Path(__file__).resolve().parents[2] / 'docker/compose.yaml').read_text()
        self.assertIn('beidou.character.id: ${CHARACTER_ID:-}', compose)
        self.assertEqual('42', state['client']['Config']['Labels']['beidou.character.id'])
        self.assertTrue(any(c[0] == 'exec' and 'open' in c for c in state['calls']))

    def test_cross_partition_cache_is_not_created_or_mounted(self):
        self.prepare(cid=True)
        live = self.private_root / 'live/other'
        live.mkdir(parents=True)
        (self.workbench / 'cache').symlink_to(live / 'cache', target_is_directory=True)
        result = self.invoke('open')
        self.assertNotEqual(0, result.returncode)
        self.assertEqual('cache_dir_unavailable', json.loads(result.stdout)['error']['code'])
        self.assertFalse((live / 'cache').exists())
        calls = json.loads(self.state_path.read_text())['calls']
        self.assertFalse(any(c[0] in ('run', 'compose') for c in calls))

    def test_missing_account_and_server_without_network_do_not_start_client(self):
        self.prepare()
        config = self.workbench / 'config.yml'
        original = config.read_bytes()
        config.unlink()
        result = self.invoke('login')
        self.assertNotEqual(0, result.returncode)
        self.assertEqual('workbench_config_invalid', json.loads(result.stdout)['error']['code'])
        state = json.loads(self.state_path.read_text())
        self.assertFalse(state.get('client'))
        config.write_bytes(original)
        config.chmod(0o600)
        state['server']['NetworkSettings']['Networks'] = {}
        self.state_path.write_text(json.dumps(state))
        result = self.invoke('login')
        self.assertNotEqual(0, result.returncode)
        self.assertEqual('target_invalid', json.loads(result.stdout)['error']['code'])
        self.assertFalse(json.loads(self.state_path.read_text()).get('client'))

    def test_old_image_cannot_start_or_replace_an_instance(self):
        self.prepare(cid=True)
        self.assertEqual(0, self.invoke('open').returncode)
        state = json.loads(self.state_path.read_text())
        del state['images'][state['compose_env']['CLIENT_IMAGE']]['Config']['Labels']['beidou.workbench.config']
        before = len(state['calls'])
        self.state_path.write_text(json.dumps(state))
        for options in (['rebuild'], ['rebuild', '--reuse-image']):
            failed = self.invoke(*options)
            self.assertEqual('image_config_incompatible', json.loads(failed.stdout)['error']['code'])
        state = json.loads(self.state_path.read_text())
        self.assertFalse(any(c[0] in ('stop', 'rm', 'compose', 'run') for c in state['calls'][before:]))
        del state['client']['Config']['Labels']['beidou.workbench.config']
        self.state_path.write_text(json.dumps(state))
        for action in (('open',), ('login',), ('quick', 'hunt'), ('script', 'start', 'test.lua')):
            failed = self.invoke(*action)
            self.assertEqual('image_config_incompatible', json.loads(failed.stdout)['error']['code'])
        for action in (('status',), ('script', 'cancel', '--session', 'fixture'), ('quick', 'idle'), ('stop',), ('close',)):
            self.assertEqual(0, self.invoke(*action).returncode)
        for command in ('open', 'login'):
            failed = self.invoke(command)
            self.assertEqual('image_config_incompatible', json.loads(failed.stdout)['error']['code'])
        self.assertIsNone(json.loads(self.state_path.read_text())['client'])

    def test_bad_config_does_not_stop_the_current_instance(self):
        self.prepare(cid=True)
        self.assertEqual(0, self.invoke('open').returncode)
        (self.workbench / 'config.yml').write_text('account: {username: fixture, world: 1}')
        failed = self.invoke('rebuild')
        self.assertEqual('workbench_config_invalid', json.loads(failed.stdout)['error']['code'])
        self.assertTrue(json.loads(self.state_path.read_text())['client']['State']['Running'])
