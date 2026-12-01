"""Compile and run the GUI native skill-up offline contracts."""
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class NativeSkillUpTests(unittest.TestCase):
    def compile_and_run(self, name):
        source = ROOT / 'beidou-ijl15' / 'tests' / name
        with tempfile.TemporaryDirectory() as tmp:
            executable = pathlib.Path(tmp) / 'test'
            subprocess.run([
                'g++', '-std=c++17', '-Wall', '-Wextra', '-Werror',
                '-I', str(ROOT / 'shared/lua-runtime'), str(source), '-o', str(executable),
            ], check=True)
            subprocess.run([str(executable)], check=True)

    def test_protocol(self):
        self.compile_and_run('native_skill_up_protocol.cpp')

    def test_facts(self):
        self.compile_and_run('native_skill_up_facts.cpp')

    def test_transport(self):
        self.compile_and_run('native_skill_up_transport.cpp')

    def test_resident_action_reuses_the_native_dispatch_transaction(self):
        bridge = (ROOT / 'beidou-ijl15/ezorsia/AgentBridge.cpp').read_text()
        self.assertEqual(bridge.count('bool DispatchNativeSkillUp('), 2)  # declaration + definition
        self.assertIn('DispatchNativeSkillUp(request, nativeSkillUpPending, false, reason)', bridge)
        dispatch = bridge.split('bool DeliverTickTransaction(', 1)[1].split('bool DeliverTickAction(', 1)[0]
        gate, resident = dispatch.split('} else if (kind == ActionKind::SkillUp) {', 1)
        resident = resident.split('} else if (kind == ActionKind::Equip)', 1)[0]
        self.assertIn('if (!input.DispatchPending() || !tickInput.ContinuousReleased()) return true;', gate)
        self.assertLess(resident.index('input.TakeDispatch(now)'),
                        resident.index('DispatchNativeSkillUp(nativeSkillUpActionAdmission'))
        self.assertIn('nativeSkillUpActionPending, true, reason)', resident)
        self.assertIn('result.dispatched = result.dispatched && nativeSkillUpActionInvoked;', bridge)
        self.assertIn('nativeSkillUpActionPending.ConfirmResident(', bridge)
        channel = bridge.split('bool SkillUpChannelAvailable(bool resident) {', 1)[1].split('\n}', 1)[0]
        self.assertIn('if (!resident) return !tickRuntime.Controlling() && tickAdapter.Released();', channel)
        self.assertIn('return tickRuntime.Controlling() && transactionInput.Intent().kind == MapleControl::ActionKind::SkillUp', channel)
        self.assertIn('&& tickInput.ContinuousReleased()', channel)

    def test_reconcile_does_not_invoke_skill_event(self):
        bridge = (ROOT / 'beidou-ijl15/ezorsia/AgentBridge.cpp').read_text()
        reconcile = bridge.split('BeiDouBridge::NativeSkillUp::TickReconcile(', 1)[1].split(
            'if (now - lastPublishedAt', 1)[0]
        self.assertNotIn('calls.Request(', reconcile)
        self.assertNotIn('NativeCalls<', reconcile)
