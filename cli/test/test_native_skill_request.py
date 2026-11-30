import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.errors import ClientError
from beidou_pilot.skill_up import _native_skill_request, preflight_skill_up, reconcile_skill_up, skill_up_once


class NativeTickSkillDispatchTest(unittest.TestCase):
    def test_nonzero_skill_retries_only_known_rejection_at_native_cadence(self):
        root = Path(__file__).resolve().parents[2]
        bridge = root / 'beidou-ijl15/ezorsia'
        source = (bridge / 'AgentBridge.cpp').read_text(encoding='utf-8')
        start = source.index('bool DeliverTickAction(')
        end = source.index('bool DeliverTickInput()', start)
        with tempfile.TemporaryDirectory() as directory:
            build = Path(directory)
            # Compile the real dispatch function. The C++ fixture replaces only its Win32-facing dependencies.
            (build / 'deliver_tick_action.inc').write_text(source[start:end], encoding='utf-8')
            executable = build / 'native-tick-skill-dispatch-contract'
            subprocess.run([
                'g++', '-std=c++14', '-Wall', '-Wextra', '-Werror',
                f'-I{build}', f'-I{bridge}', f'-I{root / "shared/lua-runtime"}',
                str(root / 'cli/test/native_tick_skill_dispatch_contract.cpp'), '-o', str(executable),
            ], check=True)
            subprocess.run([str(executable)], check=True, timeout=10)


class NativeSkillRequestTest(unittest.TestCase):
    def test_reconcile_publishes_only_independent_request(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            backend = SimpleNamespace(root=path, name='beidou', instance='default', paths=SimpleNamespace(bridge=path))
            new_id, old_id = 'a' * 32, 'b' * 32
            state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                     'character': {'id': 7}}
            (path / ('skill-up-reconcile-result-' + new_id + '.json')).write_text(json.dumps(
                {'protocol': 1, 'request_id': new_id, 'status': 'confirmed', 'reason': 'skill_up_observed_delta'}))
            with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
                  patch('beidou_pilot.skill_up.uuid.uuid4', return_value=SimpleNamespace(hex=new_id))):
                bridge.return_value.snapshot.return_value = state
                result = reconcile_skill_up(backend, 1000, old_id)
            self.assertEqual(result['status'], 'confirmed')
            self.assertEqual((path / 'skill-up-reconcile.txt').read_text().split()[-1], old_id)
            self.assertFalse((path / 'skill-up.txt').exists())

    def test_reconcile_confirmed_can_be_queried_again(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            backend = SimpleNamespace(root=path, name='beidou', instance='default', paths=SimpleNamespace(bridge=path))
            original, first, second = 'd' * 32, 'a' * 32, 'b' * 32
            for request_id in (first, second):
                (path / ('skill-up-reconcile-result-' + request_id + '.json')).write_text(json.dumps(
                    {'protocol': 1, 'request_id': request_id, 'status': 'confirmed', 'reason': 'skill_up_observed_delta'}))
            with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
                  patch('beidou_pilot.skill_up.uuid.uuid4', side_effect=[SimpleNamespace(hex=first), SimpleNamespace(hex=second)])):
                bridge.return_value.snapshot.return_value = {'instance_id': 'i', 'run_id': 'r',
                    'scene_generation': 8, 'ready': True, 'character': {'id': 7}}
                one = reconcile_skill_up(backend, 1000, original)
                (path / 'skill-up-reconcile.txt').unlink()  # 桥消费首个请求
                two = reconcile_skill_up(backend, 1000, original)
            self.assertEqual((one['status'], two['status']), ('confirmed', 'confirmed'))
            self.assertEqual((one['original_request_id'], two['original_request_id']), (original, original))
            self.assertNotEqual(one['request_id'], two['request_id'])
            self.assertFalse((path / 'skill-up.txt').exists())

    def test_reconcile_timeout_is_unknown_without_skill_event(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            backend = SimpleNamespace(root=path, name='beidou', instance='default', paths=SimpleNamespace(bridge=path))
            with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
                  patch('beidou_pilot.skill_up.time.monotonic', side_effect=[0, 3])):
                bridge.return_value.snapshot.return_value = {'instance_id': 'i', 'run_id': 'r',
                    'scene_generation': 8, 'ready': True, 'character': {'id': 7}}
                with self.assertRaises(ClientError) as raised:
                    reconcile_skill_up(backend, 1000, 'd' * 32)
            self.assertEqual(raised.exception.code, 'skill_up_reconcile_unknown')
            self.assertEqual(raised.exception.details['original_request_id'], 'd' * 32)
            self.assertFalse((path / 'skill-up.txt').exists())

    def test_reconcile_unresolved_does_not_issue_skill_request(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            backend = SimpleNamespace(root=path, name='beidou', instance='default', paths=SimpleNamespace(bridge=path))
            new_id, old_id = 'c' * 32, 'd' * 32
            (path / ('skill-up-reconcile-result-' + new_id + '.json')).write_text(json.dumps(
                {'protocol': 1, 'request_id': new_id, 'status': 'unresolved', 'reason': 'skill_up_confirmation_pending'}))
            with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
                  patch('beidou_pilot.skill_up.uuid.uuid4', return_value=SimpleNamespace(hex=new_id))):
                bridge.return_value.snapshot.return_value = {'instance_id': 'i', 'run_id': 'r',
                    'scene_generation': 8, 'ready': True, 'character': {'id': 7}}
                result = reconcile_skill_up(backend, 1000, old_id)
            self.assertEqual(result['status'], 'unresolved')
            self.assertFalse((path / 'skill-up.txt').exists())

    def test_previously_supported_beginner_is_explicitly_unavailable(self):
        backend = SimpleNamespace(name='beidou')
        for skill in (10001000, 1009, 22001000):
            with self.subTest(skill=skill), self.assertRaises(ClientError) as raised:
                preflight_skill_up(backend, skill, 1)
            self.assertEqual(raised.exception.code, 'skill_up_unsupported')

    def test_job210_ordinary_skills_are_allowed_for_matching_job(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = unittest.mock.Mock(return_value={'skills_complete': True, 'character_id': 7, 'skills': {}})
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 210, 'skill_points': 3}}
        with patch('beidou_pilot.skill_up.BridgeClient') as bridge:
            bridge.return_value.snapshot.return_value = state
            for skill in (2100000, 2101001, 2101002, 2101003, 2101004, 2101005):
                with self.subTest(skill=skill):
                    self.assertEqual(preflight_skill_up(backend, skill, 1)[3], 3)
            state['character']['job'] = 220
            self.assertEqual(preflight_skill_up(backend, 2101002, 1)[4], 0)
            state['character']['job'] = 2211
            with self.assertRaises(ClientError) as raised:
                preflight_skill_up(backend, 2101002, 1)
            self.assertEqual(raised.exception.code, 'skill_up_unsupported')

    def test_missing_level_is_zero_only_with_complete_matching_records(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        learned = {'skills_complete': True, 'character_id': 7, 'skills': {}}
        backend.read = unittest.mock.Mock(return_value=learned)
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 311, 'skill_points': 3}}
        with patch('beidou_pilot.skill_up.BridgeClient') as bridge:
            bridge.return_value.snapshot.return_value = state
            self.assertEqual(preflight_skill_up(backend, 3101003, 1)[4], 0)
            for complete, character_id in ((False, 7), (True, 8)):
                learned.update(skills_complete=complete, character_id=character_id)
                with self.subTest(complete=complete, character_id=character_id), self.assertRaises(ClientError) as raised:
                    preflight_skill_up(backend, 3101003, 1)
                self.assertEqual(raised.exception.code, 'skills_unavailable')

    def test_special_fixed_levels_and_outside_group_candidates_refused(self):
        backend = SimpleNamespace(name='beidou')
        for skill in (1009, 1010, 1011, 1020, 10001009, 10001010, 10001011, 10001020,
                      20001009, 20001010, 20001011, 20001020, 20011009, 20011010, 20011011,
                      20011020, 22001000, 5230000):
            with self.subTest(skill=skill), self.assertRaises(ClientError) as raised:
                preflight_skill_up(backend, skill, 1)
            self.assertEqual(raised.exception.code, 'skill_up_unsupported')

    def test_normal_insufficient_sp_never_publishes(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = unittest.mock.Mock(return_value={'skills_complete': True, 'character_id': 7, 'skills': {}})
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 100, 'skill_points': 0}}
        with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
              patch('beidou_pilot.skill_up._native_skill_request') as publish):
            bridge.return_value.snapshot.return_value = state
            with self.assertRaises(ClientError) as raised:
                skill_up_once(backend, 1001003)
        self.assertEqual(raised.exception.code, 'insufficient_skill_points')
        publish.assert_not_called()

    def test_full_call_published_invalid_or_missing_response_is_unknown(self):
        for invalid in (False, True):
            with self.subTest(invalid=invalid), tempfile.TemporaryDirectory() as directory:
                path = Path(directory)
                backend = SimpleNamespace(root=path, name='beidou', instance='default', paths=SimpleNamespace(bridge=path))
                backend.read = unittest.mock.Mock(return_value={'skills_complete': True, 'character_id': 7, 'skills': {}})
                state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                         'character': {'id': 7, 'job': 100, 'skill_points': 3}}
                request_id = 'a' * 32
                if invalid:
                    (path / ('skill-up-result-' + request_id + '.json')).write_text(json.dumps(
                        {'protocol': 2, 'request_id': request_id, 'status': 'invoked', 'reason': 'x'}))
                with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
                      patch('beidou_pilot.skill_up.uuid.uuid4', return_value=SimpleNamespace(hex=request_id)),
                      patch('beidou_pilot.skill_up.time.monotonic', side_effect=[0, 3])):
                    bridge.return_value.snapshot.return_value = state
                    with self.assertRaises(ClientError) as raised:
                        skill_up_once(backend, 1001003)
                self.assertEqual(raised.exception.code, 'skill_up_unknown')
                self.assertEqual(raised.exception.details['request_id'], request_id)
                self.assertEqual((path / 'skill-up.txt').read_text().split()[3], request_id)
                self.assertEqual(len(list(path.glob('skill-up*.txt'))), 1)

    def test_normal_missing_level_zero_to_one_full_call(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            backend = SimpleNamespace(root=path, name='beidou', instance='default', paths=SimpleNamespace(bridge=path))
            backend.read = unittest.mock.Mock(side_effect=[{'skills_complete': True, 'character_id': 7, 'skills': {}},
                {'skills_complete': True, 'character_id': 7, 'skills': {'1001003': {'level': 1}}}])
            before = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                      'character': {'id': 7, 'job': 100, 'skill_points': 3}}
            after = {**before, 'character': {**before['character'], 'skill_points': 2}}
            request_id = 'a' * 32
            (path / ('skill-up-result-' + request_id + '.json')).write_text(json.dumps(
                {'protocol': 1, 'request_id': request_id, 'status': 'invoked', 'reason': 'skill_up_event_invoked'}))
            with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
                  patch('beidou_pilot.skill_up.reconcile_skill_up', return_value={'status': 'confirmed'}),
                  patch('beidou_pilot.skill_up.uuid.uuid4', return_value=SimpleNamespace(hex=request_id))):
                bridge.return_value.snapshot.side_effect = [before, after]
                result = skill_up_once(backend, 1001003)
            self.assertEqual((result['level_before'], result['level_after'], result['sp_before'], result['sp_after']), (0, 1, 3, 2))
            self.assertEqual(result['request_id'], request_id)

    def test_unknown_normal_sp_is_not_insufficient(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = unittest.mock.Mock(return_value={'skills_complete': True, 'character_id': 7, 'skills': {}})
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 100, 'skill_points': None}}
        with patch('beidou_pilot.skill_up.BridgeClient') as bridge:
            bridge.return_value.snapshot.return_value = state
            for value in (None, True, '3', -1):
                state['character']['skill_points'] = value
                with self.subTest(value=value), self.assertRaises(ClientError) as raised:
                    preflight_skill_up(backend, 1001003, 1)
                self.assertEqual(raised.exception.code, 'skill_points_unavailable')
            state['character']['skill_points'] = 0
            with self.assertRaises(ClientError) as raised:
                preflight_skill_up(backend, 1001003, 1)
            self.assertEqual(raised.exception.code, 'insufficient_skill_points')

    def test_beginner_candidates_cover_ordinary_adventurer_jobs(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = unittest.mock.Mock(return_value={'skills_complete': True, 'character_id': 7, 'skills': {}})
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 100, 'level': 3, 'skill_points': 0}}
        with patch('beidou_pilot.skill_up.BridgeClient') as bridge:
            bridge.return_value.snapshot.return_value = state
            for job in (100, 110, 111, 112, 120, 121, 122, 130, 131, 132,
                        200, 210, 211, 212, 220, 221, 222, 230, 231, 232,
                        300, 310, 311, 312, 320, 321, 322,
                        400, 410, 411, 412, 420, 421, 422,
                        500, 510, 511, 512, 520, 521, 522):
                state['character']['job'] = job
                for skill in (1000, 1001, 1002):
                    with self.subTest(job=job, skill=skill):
                        self.assertEqual(preflight_skill_up(backend, skill, 2)[3], 2)
            for job in (0, 113, 2001, 2200, 900):
                state['character']['job'] = job
                with self.subTest(job=job), self.assertRaises(ClientError) as raised:
                    preflight_skill_up(backend, 1000, 1)
                self.assertEqual(raised.exception.code, 'skill_up_unsupported')

    def test_beginner_missing_level_incomplete_and_insufficient_refuse_publication(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        learned = {'skills_complete': True, 'character_id': 7, 'skills': {}}
        backend.read = unittest.mock.Mock(return_value=learned)
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 100, 'level': 3, 'skill_points': 0}}
        with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
              patch('beidou_pilot.skill_up._native_skill_request') as publish):
            bridge.return_value.snapshot.return_value = state
            state['character']['level'] = None
            with self.assertRaises(ClientError) as raised:
                skill_up_once(backend, 1000)
            self.assertEqual(raised.exception.code, 'skill_points_unavailable')
            state['character']['level'] = 3
            learned['skills_complete'] = False
            with self.assertRaises(ClientError) as raised:
                skill_up_once(backend, 1000)
            self.assertEqual(raised.exception.code, 'skills_unavailable')
            learned['skills_complete'] = True
            state['character']['level'] = 1
            with self.assertRaises(ClientError) as raised:
                skill_up_once(backend, 1000)
            self.assertEqual(raised.exception.code, 'insufficient_skill_points')
            publish.assert_not_called()

    def test_invalid_beginner_pool_is_unavailable(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = unittest.mock.Mock(return_value={'skills_complete': True, 'character_id': 7,
                                                        'skills': {'1000': {'level': 7}}})
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 100, 'level': 3, 'skill_points': 0}}
        with patch('beidou_pilot.skill_up.BridgeClient') as bridge:
            bridge.return_value.snapshot.return_value = state
            with self.assertRaises(ClientError) as raised:
                preflight_skill_up(backend, 1000, 1)
        self.assertEqual(raised.exception.code, 'skill_points_unavailable')

    def test_beginner_pool_counts_all_families(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = unittest.mock.Mock(return_value={'skills_complete': True, 'character_id': 7,
            'skills': {'1000': {'level': 1}, '10001001': {'level': 2}, '20011002': {'level': 1}}})
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 100, 'level': 20, 'skill_points': 0}}
        with patch('beidou_pilot.skill_up.BridgeClient') as bridge:
            bridge.return_value.snapshot.return_value = state
            expected = preflight_skill_up(backend, 1000, 2)
        self.assertEqual(expected[3], 2)

    def test_beginner_uses_beginner_pool_and_confirms_one_point(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        before_skills = {'skills_complete': True, 'character_id': 7, 'skills': {}}
        after_skills = {'skills_complete': True, 'character_id': 7, 'skills': {'1000': {'level': 1}}}
        backend.read = unittest.mock.Mock(side_effect=[before_skills, after_skills])
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 100, 'level': 3, 'skill_points': 0}}
        with (patch('beidou_pilot.skill_up.BridgeClient') as bridge,
              patch('beidou_pilot.skill_up._native_skill_request', return_value=('request', 1000)) as publish):
            bridge.return_value.snapshot.return_value = state
            result = skill_up_once(backend, 1000)
        self.assertEqual((result['sp_before'], result['sp_after']), (2, 1))
        publish.assert_called_once_with(backend, 'i', 'r', 8, 7, 1000, 1)

    def test_single_preflight_mismatch_never_publishes(self):
        backend = SimpleNamespace(name='beidou')
        expected = ('i', 'r', 7, 2, 0, 8, 1, (3, 100, ()))
        for changed in [('i', 'other', 7, 2, 0, 8, 1, (3, 100, ())),
                        ('i', 'r', 7, 2, 0, 8, 1, (4, 100, ()) )]:
            with (self.subTest(changed=changed),
                  patch('beidou_pilot.skill_up.preflight_skill_up', return_value=changed),
                  patch('beidou_pilot.skill_up._native_skill_request') as publish):
                with self.assertRaises(ClientError) as raised:
                    skill_up_once(backend, 1000, expected)
                self.assertEqual(raised.exception.code, 'skill_state_changed')
                publish.assert_not_called()

    def test_beginner_changes_before_publication_are_refused(self):
        backend = SimpleNamespace(name='beidou')
        baseline = ('i', 'r', 7, 2, 0, 8, 1, (3, 100, tuple([None] * 12)))
        changed = list(baseline)
        for index, value in ((0, 'other'), (1, 'other'), (2, 8), (3, 1),
                             (7, (3, 100, ({'level': 1},) + tuple([None] * 11)))):
            altered = changed.copy()
            altered[index] = value
            with (self.subTest(index=index),
                  patch('beidou_pilot.skill_up.preflight_skill_up', return_value=tuple(altered)),
                  patch('beidou_pilot.skill_up._native_skill_request') as publish):
                with self.assertRaises(ClientError) as raised:
                    skill_up_once(backend, 1000, baseline)
                self.assertEqual(raised.exception.code, 'skill_state_changed')
                publish.assert_not_called()

    def test_post_invocation_observation_failures_are_unknown(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        baseline = ('i', 'r', 7, 2, 0, 8, 1, (3, 100, tuple([None] * 12)))
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 100, 'level': 3, 'skill_points': 0}}
        learned = {'skills_complete': True, 'character_id': 7, 'skills': {'1000': {'level': 1}}}
        cases = [({'instance_id': 'other'}, learned), ({'run_id': 'other'}, learned),
                 ({'scene_generation': 9}, learned), ({'character': None}, learned),
                 ({}, {'skills_complete': False, 'character_id': 7, 'skills': {}}),
                 ({}, {'skills_complete': True, 'character_id': 7, 'skills': {'1001': {'level': 1}}})]
        for state_change, observed in cases:
            backend.read = unittest.mock.Mock(return_value=observed)
            with (self.subTest(state_change=state_change, observed=observed),
                  patch('beidou_pilot.skill_up.preflight_skill_up', return_value=baseline),
                  patch('beidou_pilot.skill_up._native_skill_request', return_value=('request', 1000)) as publish,
                  patch('beidou_pilot.skill_up.BridgeClient') as bridge):
                bridge.return_value.snapshot.return_value = {**state, **state_change}
                with self.assertRaises(ClientError) as raised:
                    skill_up_once(backend, 1000, baseline)
                self.assertEqual(raised.exception.code, 'skill_up_unknown')
                publish.assert_called_once()

    def test_post_invocation_read_error_and_unconfirmed_delta_are_unknown(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        baseline = ('i', 'r', 7, 3, 3, 8, 1, (None, 210, None))
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 210, 'skill_points': 3}}
        for read_result in (ClientError('backend_failed', 'failed'),
                            {'skills_complete': True, 'character_id': 7, 'skills': {'2101002': {'level': 3}}}):
            backend.read = unittest.mock.Mock(side_effect=read_result if isinstance(read_result, Exception) else None,
                                              return_value=read_result)
            with (self.subTest(read_result=read_result),
                  patch('beidou_pilot.skill_up.preflight_skill_up', return_value=baseline),
                  patch('beidou_pilot.skill_up._native_skill_request', return_value=('request', 1000)) as publish,
                  patch('beidou_pilot.skill_up.BridgeClient') as bridge,
                  patch('beidou_pilot.skill_up.time.monotonic', side_effect=[0, 3])):
                bridge.return_value.snapshot.return_value = state
                with self.assertRaises(ClientError) as raised:
                    skill_up_once(backend, 2101002, baseline)
                self.assertEqual(raised.exception.code, 'skill_up_unknown')
                publish.assert_called_once()

    def test_job_change_after_invocation_is_unknown(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = unittest.mock.Mock(return_value={'skills_complete': True, 'character_id': 7,
                                                        'skills': {'2101002': {'level': 4}}})
        before = ('i', 'r', 7, 3, 3, 8, 1, (None, 210, None))
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 211, 'skill_points': 2}}
        with (patch('beidou_pilot.skill_up.preflight_skill_up', return_value=before),
              patch('beidou_pilot.skill_up._native_skill_request', return_value=('request', 1000)),
              patch('beidou_pilot.skill_up.BridgeClient') as bridge):
            bridge.return_value.snapshot.return_value = state
            with self.assertRaises(ClientError) as raised:
                skill_up_once(backend, 2101002, before)
        self.assertEqual(raised.exception.code, 'skill_up_unknown')

    def test_one_point_requires_observed_level_and_sp(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = lambda _: {'skills_complete': True, 'character_id': 7, 'skills': {'2101002': {'level': 4}}}
        before = ('i', 'r', 7, 3, 3, 8, 2, (None, 210, None))
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 210, 'skill_points': 2}}
        with (patch('beidou_pilot.skill_up.preflight_skill_up', return_value=before),
              patch('beidou_pilot.skill_up._native_skill_request', return_value=('request', 1000)) as publish,
              patch('beidou_pilot.skill_up.BridgeClient') as bridge):
            bridge.return_value.snapshot.return_value = state
            result = skill_up_once(backend, 2101002, before)
        publish.assert_called_once_with(backend, 'i', 'r', 8, 7, 2101002, 2)
        self.assertEqual((result['level_after'], result['sp_after']), (4, 2))
        self.assertEqual((result['request_id'], result['run_id']), ('request', 'r'))

    def test_confirmed_point_reconciles_native_pending_before_return(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = lambda _: {'skills_complete': True, 'character_id': 7, 'skills': {'2101002': {'level': 4}}}
        before = ('i', 'r', 7, 3, 3, 8, 1, (None, 210, None))
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 210, 'skill_points': 2}}
        request_id = 'a' * 32
        with (patch('beidou_pilot.skill_up.preflight_skill_up', return_value=before),
              patch('beidou_pilot.skill_up._native_skill_request', return_value=(request_id, 1000)),
              patch('beidou_pilot.skill_up.BridgeClient') as bridge,
              patch('beidou_pilot.skill_up.reconcile_skill_up', return_value={'status': 'confirmed'}) as reconcile):
            bridge.return_value.snapshot.return_value = state
            result = skill_up_once(backend, 2101002, before)
        self.assertEqual(result['level_after'], 4)
        reconcile.assert_called_once_with(backend, 2101002, request_id, expected_identity=('i', 'r', 7, 8))

    def test_confirmed_point_preserved_when_reconciliation_is_unavailable(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        backend.read = lambda _: {'skills_complete': True, 'character_id': 7, 'skills': {'2101002': {'level': 4}}}
        before = ('i', 'r', 7, 3, 3, 8, 1, (None, 210, None))
        state = {'instance_id': 'i', 'run_id': 'r', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7, 'job': 210, 'skill_points': 2}}
        for outcome in ({'status': 'unresolved'}, ClientError('skill_up_reconcile_unknown', 'unknown')):
            with (self.subTest(outcome=outcome),
                  patch('beidou_pilot.skill_up.preflight_skill_up', return_value=before),
                  patch('beidou_pilot.skill_up._native_skill_request', return_value=('a' * 32, 1000)) as publish,
                  patch('beidou_pilot.skill_up.BridgeClient') as bridge,
                  patch('beidou_pilot.skill_up.reconcile_skill_up',
                        side_effect=outcome if isinstance(outcome, Exception) else None,
                        return_value=outcome)):
                bridge.return_value.snapshot.return_value = state
                result = skill_up_once(backend, 2101002, before)
            self.assertEqual(result['level_after'], 4)
            self.assertIn(result['fence_status'], ('unresolved', 'unknown'))
            publish.assert_called_once()

    def test_reconcile_refuses_changed_identity_before_publish(self):
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        state = {'instance_id': 'i', 'run_id': 'other', 'scene_generation': 8, 'ready': True,
                 'character': {'id': 7}}
        with patch('beidou_pilot.skill_up.BridgeClient') as bridge:
            bridge.return_value.snapshot.return_value = state
            with self.assertRaises(ClientError) as raised:
                reconcile_skill_up(backend, 2101002, 'a' * 32, expected_identity=('i', 'r', 7, 8))
        self.assertEqual(raised.exception.code, 'skill_up_reconcile_identity_changed')

    def test_single_confirmed_point_returns_even_if_fence_unresolved(self):
        from beidou_pilot.cli import dispatch
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        args = SimpleNamespace(command='skill-up', skill_id=2101002, points=1)
        point = {'request_id': 'a' * 32, 'level_after': 4, 'sp_after': 2, 'fence_status': 'unresolved'}
        before = ('i', 'r', 7, 3, 3, 8, 1, (None, 210, None))
        with (patch('beidou_pilot.bridge.BridgeClient') as bridge,
              patch('beidou_pilot.skill_up.preflight_skill_up', return_value=before),
              patch('beidou_pilot.skill_up.skill_up_once', return_value=point) as once):
            bridge.return_value.directory = Path('/nonexistent-skill-test')
            self.assertEqual(dispatch(backend, args), point)
        once.assert_called_once()

    def test_batch_stops_after_confirmed_point_with_unresolved_fence(self):
        from beidou_pilot.cli import dispatch
        backend = SimpleNamespace(root=Path('/unused'), name='beidou', instance='default')
        args = SimpleNamespace(command='skill-up', skill_id=2101002, points=2)
        point = {'skill_id': 2101002, 'request_id': 'a' * 32, 'level_after': 4,
                 'sp_after': 2, 'fence_status': 'unresolved'}
        before = ('i', 'r', 7, 3, 3, 8, 2, (None, 210, None))
        with (patch('beidou_pilot.bridge.BridgeClient') as bridge,
              patch('beidou_pilot.skill_up.preflight_skill_up', return_value=before),
              patch('beidou_pilot.skill_up.skill_up_once', return_value=point) as once):
            bridge.return_value.directory = Path('/nonexistent-skill-test')
            with self.assertRaises(ClientError) as raised:
                dispatch(backend, args)
        self.assertEqual(raised.exception.code, 'skill_up_confirmation_pending')
        self.assertEqual(raised.exception.details['confirmed'], [point])
        once.assert_called_once()

    def test_rejected_response_is_not_replayed(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            backend = SimpleNamespace(paths=SimpleNamespace(bridge=path))
            request_id = 'a' * 32
            (path / ('skill-up-result-' + request_id + '.json')).write_text(json.dumps({'protocol': 1, 'request_id': request_id,
                                                                   'status': 'rejected', 'reason': 'skill_up_insufficient_level_capacity'}))
            with patch('beidou_pilot.skill_up.uuid.uuid4', return_value=SimpleNamespace(hex=request_id)):
                with self.assertRaises(ClientError) as raised:
                    _native_skill_request(backend, 'i', 'r', 1, 2, 3, 4)
            self.assertEqual(raised.exception.code, 'skill_up_insufficient_level_capacity')

    def test_native_version_rejection_is_reported_without_replay(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            backend = SimpleNamespace(paths=SimpleNamespace(bridge=path))
            request_id = 'e' * 32
            (path / ('skill-up-result-' + request_id + '.json')).write_text(json.dumps(
                {'protocol': 1, 'request_id': request_id, 'status': 'rejected', 'reason': 'skill_up_unsupported'}))
            with patch('beidou_pilot.skill_up.uuid.uuid4', return_value=SimpleNamespace(hex=request_id)):
                with self.assertRaises(ClientError) as raised:
                    _native_skill_request(backend, 'i', 'r', 1, 2, 3, 1)
            self.assertEqual(raised.exception.code, 'skill_up_unsupported')
            self.assertTrue((path / 'skill-up.txt').exists())

    def test_existing_request_is_not_overwritten(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            (path / "skill-up.txt").write_text("existing")
            backend = SimpleNamespace(paths=SimpleNamespace(bridge=path))
            with self.assertRaises(ClientError) as raised:
                _native_skill_request(backend, "instance", "run", 1, 2, 3, 4)
            self.assertEqual(raised.exception.code, "skill_up_publish_failed")
            self.assertEqual((path / "skill-up.txt").read_text(), "existing")

    def test_timeout_is_unknown_and_request_is_not_republished(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            backend = SimpleNamespace(paths=SimpleNamespace(bridge=path))
            with patch("beidou_pilot.skill_up.time.monotonic", side_effect=[0, 3]):
                with self.assertRaises(ClientError) as raised:
                    _native_skill_request(backend, "instance", "run", 1, 2, 3, 4)
            self.assertEqual(raised.exception.code, "skill_up_unknown")
            self.assertEqual(len((path / "skill-up.txt").read_text().split()), 9)
            self.assertIn('deadline_ms', raised.exception.details)
