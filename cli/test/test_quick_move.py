"""Quick movement submission and request-bound terminal contract."""
import contextlib
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.backend import ClientError
from beidou_pilot.quick_move import quick_idle, quick_move, quick_targets


class QuickMoveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.queue = Path(self.tmp.name) / "bot" / "queue"
        (self.queue / "done").mkdir(parents=True)
        (self.queue / "rejected").mkdir()
        self.backend = SimpleNamespace(root=Path(self.tmp.name), name="beidou", instance="default")
        self.legacy_state = {"scripts": [{"status": "running", "id": "session", "modules": [{"name": "lib.idle"}]}]}
        self.agent_state = {"scripts": [{"status": "running", "id": "session", "module_root": "Z:\\opt\\beidou-pilot\\bot",
                                          "modules": [{"name": "lib.agent.manager"}]}]}
        self.observed = {"instance_id": "instance", "native_values_valid": True, "character": {"id": 7},
                         "map_id": 100, "map_checksum_valid": True}

    def context(self, state, observed=None, char_id=7):
        observed = observed or self.observed
        return state, observed, {"id": char_id}

    def test_manager_importing_scheduler_receives_map_and_stop_not_the_workers(self):
        manager = self.agent_state["scripts"][0]
        manager["modules"].append({"name": "lib.agent.scheduler"})
        workers = [
            dict(manager, id=name, modules=[{"name": name}])
            for name in ("lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor")
        ]
        state = {"scripts": [*workers, manager]}
        self.observed["map_id"] = 100000000
        self.backend.read = lambda _: self.observed

        def publish(queue, kind, request_id, _created, session_id, cid, **kwargs):
            self.assertEqual((session_id, cid), (manager["id"], 7))
            (queue / "done" / request_id).write_text("ok\n")
            if kind == "move":
                self.assertEqual((kwargs["move_kind"], kwargs["target"]), ("map", "104040000"))
                (queue / "move-results" / request_id).write_text("ok\n")
            else:
                self.assertEqual(kind, "stop")

        with (
            patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)),
            patch("beidou_pilot.quick_move.BridgeClient") as bridge,
            patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish) as sent,
        ):
            bridge.return_value.snapshot.return_value = {"scripts": [manager, *workers]}
            self.assertEqual(quick_move(self.backend, "map", "104040000")["status"], "arrived")
            self.assertEqual(quick_idle(self.backend)["status"], "idle")
            self.assertEqual(sent.call_count, 2)

    def test_move_refuses_missing_duplicate_or_conflicting_manager_even_at_final_check(self):
        manager = self.agent_state["scripts"][0]
        mixed = dict(manager, id="mixed", modules=[{"name": "lib.agent.scheduler"}, *manager["modules"]])
        worker = dict(manager, id="scheduler", modules=[{"name": "lib.agent.scheduler"}])
        other = dict(worker, id="probe", module_root="/work/scripts/probe")
        self.backend.read = lambda _: self.observed
        with (
            patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_move._current_context") as current,
            patch("beidou_pilot.quick_move.BridgeClient") as bridge,
            patch("beidou_pilot.quick_move.publish_quick_command", side_effect=AssertionError("误投递")) as sent,
        ):
            for scripts in ([worker], [manager, mixed, worker], [mixed, worker, other], [other]):
                for changed in (False, True):
                    with self.subTest(scripts=scripts, changed=changed):
                        current.return_value = self.context({"scripts": [mixed, worker] if changed else scripts})
                        bridge.return_value.snapshot.return_value = {"scripts": scripts}
                        with self.assertRaises(ClientError) as error:
                            quick_move(self.backend, "map", "104040000")
                        self.assertEqual(error.exception.code, "input_busy")
            sent.assert_not_called()

    def test_move_waits_for_terminal_not_acceptance(self):
        def publish(queue, kind, request_id, *args, **kwargs):
            self.assertEqual("move", kind)
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("ok\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.legacy_state)), \
             patch("beidou_pilot.quick_move.BridgeClient") as bridge, \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            bridge.return_value.snapshot.return_value = self.legacy_state
            result = quick_move(self.backend, "npc", "guide")
        self.assertEqual("arrived", result["status"])
        self.assertTrue(result["request_id"])

    def test_map_route_and_cancelled_terminal(self):
        self.backend.read = lambda engine: self.observed if engine == "observe" else {}
        observer = SimpleNamespace(route=lambda start, goal: {"status": "ok", "legs": [
            {"from": 100, "portal": "east", "portal_at": [[42, 5]], "to": 200}]})
        def publish(queue, kind, request_id, *args, **kwargs):
            path = Path(kwargs["route_path"])
            self.assertEqual(request_id + ".json", path.name)
            self.assertEqual({"from": 100, "goal": 200, "legs": [{"map": 100, "portal": "east", "x": 42, "y": 5}]},
                             json.loads(path.read_text()))
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("rejected=cancelled\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.legacy_state)), \
             patch("beidou_pilot.quick_move.BridgeClient") as bridge, \
             patch("beidou_pilot.quick_move.NativeObserver", return_value=observer), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            bridge.return_value.snapshot.return_value = self.legacy_state
            with self.assertRaises(ClientError) as error:
                quick_move(self.backend, "map", "200")
            self.assertEqual("cancelled", error.exception.code)
            self.assertIn("已停止移动", str(error.exception))
            self.assertTrue(error.exception.details["request_id"])

    def test_agent_move_rejects_changed_map_before_publish(self):
        (self.queue.parent / "targets.json").write_text(json.dumps({"map_id": 100, "npcs": [{"name": "guide"}]}))
        for changed in ({"map_id": 101}, {"map_checksum_valid": False}):
            with self.subTest(changed=changed), \
                 patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
                 patch("beidou_pilot.quick_move._current_context",
                       return_value=self.context(self.agent_state, self.observed | changed)), \
                 patch("beidou_pilot.quick_move.publish_quick_command") as publish:
                self.backend.read = lambda _: self.observed
                with self.assertRaises(ClientError):
                    quick_move(self.backend, "npc", "guide")
                publish.assert_not_called()

    def test_agent_move_missing_target_group(self):
        (self.queue.parent / "targets.json").write_text(json.dumps({"map_id": 100}))
        self.backend.read = lambda _: self.observed
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.agent_state)), \
             patch("beidou_pilot.quick_move.publish_quick_command") as publish:
            with self.assertRaises(ClientError) as error:
                quick_move(self.backend, "npc", "guide")
            self.assertEqual("targets_invalid", error.exception.code)
            publish.assert_not_called()

    def test_quick_targets_uses_current_character_only(self):
        (self.queue.parent / "targets.json").write_text(json.dumps({"map_id": 100, "npcs": []}))
        with patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.agent_state)):
            self.assertEqual(100, quick_targets(self.backend)["map_id"])

    def test_plugin_driver_session_is_sidecar(self):
        from beidou_pilot.bot_package import is_bot_sidecar

        root = "Z:\\opt\\beidou-pilot\\bot"
        driver = {"id": "driver", "status": "running", "module_root": root, "modules": [{"name": "lib.growth_admission"}]}
        main = {
            "id": "main",
            "status": "running",
            "module_root": root,
            "modules": [{"name": "lib.plugin_host"}, {"name": "lib.growth_admission"}],
        }
        self.assertTrue(is_bot_sidecar(driver))
        self.assertFalse(is_bot_sidecar(main))

    def test_idle_ignores_plugin_driver_session(self):
        state = {"scripts": [
            {"id": "main", "status": "running", "module_root": "Z:\\opt\\beidou-pilot\\bot",
             "modules": [{"name": "lib.plugin_host"}, {"name": "lib.idle"}]},
            {"id": "driver", "status": "running", "module_root": "Z:\\opt\\beidou-pilot\\bot",
             "modules": [{"name": "lib.growth_admission"}]},
        ]}
        def publish(queue, kind, request_id, *args):
            self.assertEqual("stop", kind)
            self.assertEqual("main", args[1])
            (queue / "done" / request_id).write_text("ok\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            self.assertEqual("idle", quick_idle(self.backend)["status"])

    def test_idle_waits_for_receipt(self):
        def publish(queue, kind, request_id, *args):
            self.assertEqual("stop", kind)
            (queue / "done" / request_id).write_text("ok\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.legacy_state)), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            self.assertEqual("idle", quick_idle(self.backend)["status"])

    def test_agent_move_keeps_destination_and_optional_defense_preferences(self):
        agent_state = self.agent_state
        (self.queue.parent / "targets.json").write_text(json.dumps({
            "map_id": 100,
            "platforms": [{"index": 5, "left": 20, "right": 30, "center": 25, "y": 30}],
        }))
        published = {}

        def publish(queue, kind, request_id, *args, **kwargs):
            published.update(kwargs)
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("ok\n")

        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(agent_state)), \
             patch("beidou_pilot.quick_move.BridgeClient") as bridge, \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            bridge.return_value.snapshot.return_value = agent_state
            self.backend.read = lambda _engine: self.observed
            for options in ({}, {"skill_id": 2001004}, {"skill_id": 4001002, "proximity_range": 90}):
                with self.subTest(options=options):
                    result = quick_move(self.backend, "platform", "5", avoid_damage=True, **options)
                    self.assertEqual("arrived", result["status"])
                    self.assertEqual(("platform", "5"), (published["move_kind"], published["target"]))
                    self.assertEqual({"avoid_damage": 1, **options}, published["extra"])

    def test_invalid_defense_preferences_do_not_start_movement(self):
        for options in ({"skill_id": 2001004}, {"avoid_damage": True, "skill_id": 0},
                        {"avoid_damage": True, "proximity_range": 90},
                        {"avoid_damage": True, "skill_id": 2001004, "proximity_range": -10}):
            with self.subTest(options=options), self.assertRaises(ClientError) as error:
                quick_move(self.backend, "platform", "5", **options)
            self.assertEqual("invalid_combat_option", error.exception.code)

    def test_agent_move_to_portal_resolves_targets_portal(self):
        agent_state = {
            "scripts": [{"status": "running", "id": "session",
                         "module_root": "Z:\\opt\\beidou-pilot\\bot",
                         "modules": [{"name": "lib.agent.manager"}]}],
            "character": {"x": 10, "y": 20},
        }
        (self.queue.parent / "targets.json").write_text(json.dumps({
            "map_id": 100,
            "portals": [{"index": 3, "name": "east", "x": 5, "y": 6, "label": "传送门 east"}],
        }))
        published = {}

        def publish(queue, kind, request_id, *args, **kwargs):
            published.update(kwargs)
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("ok\n")

        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(agent_state)), \
             patch("beidou_pilot.quick_move.BridgeClient") as bridge, \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            bridge.return_value.snapshot.return_value = agent_state
            self.backend.read = lambda _engine: self.observed
            result = quick_move(self.backend, "portal", "east")
        self.assertEqual("arrived", result["status"])
        self.assertEqual("portal", published["move_kind"])
        self.assertEqual("east", published["target"])

    def test_missing_executor_requires_current_character_confirmation(self):
        goal = {"kind": "idle", "status": "ready", "character_id": 7}
        observer = {"id": "resident-primary-goal", "status": "running", "return_value": goal}
        state = {"scripts": [{"id": "old", "status": "failed", "control_released": True}], "observers": [observer]}
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)), \
             patch("beidou_pilot.quick_move.publish_quick_command") as publish:
            idle = quick_idle(self.backend)
            self.assertEqual("idle", idle["status"])
            self.assertIs(idle["manager_running"], False)
            for changes in (
                {"status": "waiting_release"}, {"status": "transaction_unknown"}, {"status": "stopped"},
                {"character_id": 8}, {"executor_session_id": "old"},
            ):
                with self.subTest(changes=changes):
                    observer["return_value"] = goal | changes
                    with self.assertRaises(ClientError) as error:
                        quick_idle(self.backend)
                    self.assertEqual("idle_not_confirmed", error.exception.code)
                    self.assertEqual("no_active_session", error.exception.details["reason"])
            publish.assert_not_called()

    def test_idle_fences_only_pending_reward_for_the_last_released_manager(self):
        session = "d" * 32
        manager = dict(self.agent_state["scripts"][0], id=session, status="completed", control_released=True,
                       return_reason="reward_handoff", return_value={"character_id": 7, "session": session})
        goal = {"kind": "idle", "status": "ready", "character_id": 7}
        observer = {"id": "resident-primary-goal", "status": "running", "return_value": goal}
        state = {"scripts": [manager], "observers": [observer], "held_keys": []}
        wake = self.queue.parent / "reward.request"
        stop = self.queue.parent / "reward.stop"
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)), \
             patch("beidou_pilot.quick_move.publish_quick_command") as publish:
            for signal in (None, "e" * 32 + "\n"):
                if signal:
                    wake.write_text(signal)
                self.assertFalse(quick_idle(self.backend)["manager_running"])
                self.assertFalse(stop.exists())
            wake.write_text(session + "\n")
            for keys, released, cid in (([37], True, 7), ([], False, 7), ([], True, 8)):
                state["held_keys"], manager["control_released"], manager["return_value"]["character_id"] = keys, released, cid
                with self.assertRaises(ClientError) as error:
                    quick_idle(self.backend)
                self.assertEqual("idle_not_confirmed", error.exception.code)
                self.assertFalse(stop.exists())
            manager["return_value"]["character_id"] = 7
            self.assertEqual("idle", quick_idle(self.backend)["status"])
            self.assertEqual(stop.read_bytes(), wake.read_bytes())
            publish.assert_not_called()
