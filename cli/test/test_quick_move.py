"""Quick movement submission and request-bound terminal contract."""
import contextlib
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.backend import ClientError
from beidou_pilot.client_actions import execute
from beidou_pilot.quick_mailbox import publish_quick_command
from beidou_pilot.quick_move import quick_idle, quick_move


class QuickMoveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.queue = Path(self.tmp.name) / "bot" / "queue"
        (self.queue / "done").mkdir(parents=True)
        (self.queue / "rejected").mkdir()
        self.backend = SimpleNamespace(root=Path(self.tmp.name), name="beidou", instance="default")
        self.backend.runtime = SimpleNamespace(run_id="run", character_id=7)
        self.agent_state = {
            "instance_id": "instance", "run_id": "run", "scene_generation": 3,
            "character": {"id": 7}, "map_id": 100, "ready": True,
            "scripts": [{"status": "running", "id": "session", "module_root": "Z:\\opt\\beidou-pilot\\bot",
                         "modules": [{"name": "lib.agent.manager"}]}],
        }
        self.observed = {"instance_id": "instance", "native_values_valid": True, "character": {"id": 7},
                         "map_id": 100, "map_checksum_valid": True}

    def context(self, state, observed=None, char_id=7):
        observed = observed or self.observed
        return state, observed, {"id": char_id, "action_idle": True}

    def test_handoff_queues_npc_and_targeted_stop_without_input_control(self):
        self.backend.read = lambda _: self.observed
        (self.queue.parent / "targets.json").write_text(
            '{"map_id":100,"scene_generation":3,"npcs":[{"name":"拉克里斯"}]}'
        )
        manager = self.agent_state["scripts"][0]
        manager.update(status="completed", reason="script_returned", control_released=True,
                       return_reason="agent_handoff", return_value={"done": True, "character_id": 7,
                                                                     "command_handoff": True})
        events = []
        with (
            patch("beidou_pilot.control.control", side_effect=AssertionError("收件不能争抢输入")),
            patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", return_value=self.agent_state),
        ):
            with self.assertRaises(ClientError) as error:
                quick_move(self.backend, "npc", "拉克里斯", progress=events.append)
            self.assertEqual(error.exception.code, "input_busy")
            self.assertFalse(list(self.queue.glob("*.cmd")) or events)
            (self.queue.parent / "agent-operation.request").write_text("session\n")
            move = quick_move(self.backend, "npc", "拉克里斯", progress=events.append)
            stop = quick_idle(self.backend, if_request_id=move["request_id"])
        self.assertEqual(events, [{"requestId": move["request_id"]}])
        self.assertEqual(stop["target_request_id"], move["request_id"])
        for index, reply in enumerate((move, stop), 1):
            self.assertEqual(reply["status"], "queued")
            fields = dict(line.split("=", 1) for line in (self.queue / f"slot{index}.cmd").read_text().splitlines())
            self.assertEqual(fields["id"], reply["request_id"])
            self.assertEqual((fields["session_id"], fields["character_id"]), ("session", "7"))
            if index == 1:
                self.assertEqual((fields["map_id"], fields["scene_generation"]), ("100", "3"))
            else:
                self.assertEqual((fields["kind"], fields["if_request_id"]), ("stop", move["request_id"]))
                self.assertNotIn("scene_generation", fields)

    def test_map_transition_allows_only_stop_and_map_destination(self):
        state = dict(self.agent_state, ready=False, map_id=None, position=None)
        with (
            patch("beidou_pilot.control.control", side_effect=AssertionError("不能争抢动作锁")),
            patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", return_value=state),
        ):
            self.assertEqual(quick_idle(self.backend)["status"], "queued")
            self.assertEqual(quick_move(self.backend, "map", "100000000")["status"], "queued")
            for kind in ("platform", "npc", "player", "portal"):
                with self.subTest(kind=kind), self.assertRaises(ClientError):
                    quick_move(self.backend, kind, "1")
        command = (self.queue / "slot2.cmd").read_text()
        self.assertIn("target=100000000\n", command)
        self.assertNotIn("scene_generation", command)
        self.assertNotIn("map_id", command)
        self.assertEqual(len(list(self.queue.glob("*.cmd"))), 2)

    def test_transition_between_samples_keeps_identity_checks(self):
        observed = dict(self.observed, map_id=None, native_values_valid=False, map_checksum_valid=False)
        self.backend.read = lambda _: observed
        with patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", return_value=self.agent_state):
            self.assertEqual(quick_idle(self.backend)["status"], "queued")
            observed["character"] = {"id": 8}
            with self.assertRaises(ClientError) as error:
                quick_idle(self.backend)
            self.assertEqual(error.exception.code, "character_changed")
        self.assertEqual(len(list(self.queue.glob("*.cmd"))), 1)

    def test_no_manager_cannot_confirm_idle_without_ready(self):
        state = dict(self.agent_state, ready=False, map_id=None, held_keys=[], scripts=[],
                     command={"status": "idle"}, character={"id": 7, "action_idle": True})
        with (
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()) as lock,
            patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", return_value=state),
            self.assertRaises(ClientError),
        ):
            quick_idle(self.backend)
        lock.assert_called_once()
        self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_idle_waits_for_fresh_identity_before_single_stop(self):
        self.backend.read = lambda _: self.observed
        stale = ClientError("stale_bridge_state", "长帧", {"age_seconds": 1.1255})
        state = dict(self.agent_state, instance_id="instance", run_id="run", ready=True, character={"id": 7})

        def publish(queue, kind, request_id, _created, session_id, cid, *, extra):
            self.assertIsNone(extra)
            self.assertEqual((kind, session_id, cid), ("stop", "session", 7))
            (queue / "done" / request_id).write_text("ok\n")

        with (
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", side_effect=[stale, state]) as read,
            patch("beidou_pilot.quick_move.time.sleep") as sleep,
            patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish) as sent,
        ):
            self.assertEqual(quick_idle(self.backend)["status"], "idle")
            self.assertEqual(read.call_count, 2)
            sleep.assert_called_once_with(0.05)
            sent.assert_called_once()
            read.side_effect = [state]
            sent.side_effect = stale
            with self.assertRaises(ClientError):
                quick_idle(self.backend)
            self.assertEqual(sent.call_count, 2)

    def test_idle_cannot_follow_replacement_or_wait_forever(self):
        self.backend.read = lambda _: self.observed
        stale = ClientError("stale_bridge_state", "长帧", {"age_seconds": 1.15})
        state = dict(self.agent_state, instance_id="instance", run_id="run", ready=True, character={"id": 7})
        for readings, code, ticks in (
            ([stale, stale], "stale_bridge_state", [0, 0, 0.5]),
            ([ClientError("stale_bridge_state", "未来", {"age_seconds": -1})], "stale_bridge_state", [0]),
            ([stale, dict(state, run_id="next")], "bridge_identity_changed", [0, 0]),
            ([stale, dict(state, instance_id="other")], "bridge_identity_changed", [0, 0]),
            ([stale, dict(state, character={"id": 8})], "character_changed", [0, 0]),
            ([stale, dict(state, ready=False, character=None)], "character_unavailable", [0, 0]),
            ([stale, dict(state, scripts=[], held_keys=[39], character={"id": 7, "action_idle": True})],
             "idle_not_confirmed", [0, 0]),
        ):
            with (
                self.subTest(code=code, readings=readings),
                patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
                patch("beidou_pilot.quick_move.time.monotonic", side_effect=ticks),
                patch("beidou_pilot.quick_move.time.sleep"),
                patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", side_effect=readings),
                patch("beidou_pilot.quick_move.publish_quick_command") as sent,
            ):
                with self.assertRaises(ClientError) as error:
                    quick_idle(self.backend)
                self.assertEqual(error.exception.code, code)
                sent.assert_not_called()

    def test_move_does_not_wait_on_stale_snapshot(self):
        stale = ClientError("stale_bridge_state", "长帧", {"age_seconds": 1.15})
        with (
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", side_effect=stale) as read,
            patch("beidou_pilot.quick_move.time.sleep") as sleep,
            self.assertRaises(ClientError) as error,
        ):
            execute(self.backend, {"action": "move", "kind": "map", "target": "100"}, self.fail)
        self.assertIs(error.exception, stale)
        read.assert_called_once()
        sleep.assert_not_called()

    def test_manager_importing_scheduler_receives_map_and_stop_not_the_workers(self):
        manager = self.agent_state["scripts"][0]
        manager["modules"].append({"name": "lib.agent.scheduler"})
        workers = [
            dict(manager, id=name, modules=[{"name": name}])
            for name in ("lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor", "lib.kpq.run", "lib.lpq.run")
        ]
        state = dict(self.agent_state, scripts=[*workers, manager], map_id=100000000)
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
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)),
            patch("beidou_pilot.quick_move.BridgeClient") as bridge,
            patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish) as sent,
        ):
            bridge.return_value.snapshot.return_value = dict(state, scripts=[manager, *workers])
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
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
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
        self.backend.read = lambda _: self.observed
        targets = {"map_id": 100, "scene_generation": 3, "npcs": [{"name": "guide"}]}
        (self.queue.parent / "targets.json").write_text(json.dumps(targets))
        events = []

        def progress(event):
            fields = dict(line.split("=", 1) for line in (self.queue / "slot1.cmd").read_text().splitlines())
            self.assertEqual(fields["kind"], "move")
            if not events:
                self.assertEqual(event, {"requestId": fields["id"]})
                (self.queue / "done" / fields["id"]).write_text("ok\n")
            else:
                self.assertEqual(event, {"moveAccepted": True})
                (self.queue / "move-results" / fields["id"]).write_text("ok\n")
            events.append(event)

        with (
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.agent_state)),
            patch("beidou_pilot.quick_move.BridgeClient") as bridge,
            patch("beidou_pilot.quick_move.time.sleep", side_effect=AssertionError("回执未按预期到达")),
        ):
            bridge.return_value.snapshot.return_value = self.agent_state
            result = execute(self.backend, {"action": "move", "kind": "npc", "target": "guide"}, progress)
            self.assertEqual(events, [{"requestId": result["request_id"]}, {"moveAccepted": True}])
        self.assertEqual("arrived", result["status"])
        self.assertTrue(result["request_id"])

    def test_map_route_and_cancelled_terminal(self):
        self.backend.read = lambda engine: self.observed if engine == "observe" else {}
        def publish(queue, kind, request_id, *args, **kwargs):
            self.assertEqual((kwargs["move_kind"], kwargs["target"]), ("map", "200"))
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("rejected=cancelled\n")
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.agent_state)), \
             patch("beidou_pilot.quick_move.BridgeClient") as bridge, \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            bridge.return_value.snapshot.return_value = self.agent_state
            with self.assertRaises(ClientError) as error:
                quick_move(self.backend, "map", "200")
            self.assertEqual("cancelled", error.exception.code)
            self.assertIn("已停止移动", str(error.exception))
            self.assertTrue(error.exception.details["request_id"])

    def test_agent_move_rejects_changed_map_before_publish(self):
        targets = {"map_id": 100, "scene_generation": 3, "npcs": [{"name": "guide"}]}
        (self.queue.parent / "targets.json").write_text(json.dumps(targets))
        for changed in ({"map_id": 101}, {"map_checksum_valid": False}):
            with self.subTest(changed=changed), \
                 patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
                 patch("beidou_pilot.quick_move._current_context",
                       return_value=self.context(self.agent_state, self.observed | changed)), \
                 patch("beidou_pilot.quick_move.publish_quick_command") as publish:
                self.backend.read = lambda _: self.observed
                with self.assertRaises(ClientError):
                    quick_move(self.backend, "npc", "guide")
                publish.assert_not_called()

    def test_agent_move_missing_target_group(self):
        (self.queue.parent / "targets.json").write_text(json.dumps({"map_id": 100, "scene_generation": 3}))
        self.backend.read = lambda _: self.observed
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.agent_state)), \
             patch("beidou_pilot.quick_move.publish_quick_command") as publish:
            with self.assertRaises(ClientError) as error:
                quick_move(self.backend, "npc", "guide")
            self.assertEqual("targets_invalid", error.exception.code)
            publish.assert_not_called()

    def test_same_map_object_from_previous_scene_cannot_be_reused(self):
        self.backend.read = lambda _: self.observed
        targets = {"map_id": 100, "scene_generation": 2, "npcs": [{"name": "guide"}]}
        (self.queue.parent / "targets.json").write_text(json.dumps(targets))
        with (
            patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", return_value=self.agent_state),
            self.assertRaises(ClientError) as error,
        ):
            quick_move(self.backend, "npc", "guide")
        self.assertEqual(error.exception.code, "targets_stale")
        self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_unknown_session_cannot_receive_stop(self):
        state = {"scripts": [{"id": "other", "status": "running", "modules": []}]}
        with (
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)),
            patch("beidou_pilot.quick_move.publish_quick_command") as publish,
        ):
            with self.assertRaises(ClientError) as error:
                quick_idle(self.backend)
            self.assertEqual(error.exception.code, "input_busy")
            publish.assert_not_called()

    def test_idle_waits_for_receipt(self):
        def publish(queue, kind, request_id, *args, **kwargs):
            self.assertEqual("stop", kind)
            (queue / "done" / request_id).write_text("ok\n")
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.agent_state)), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            result = quick_idle(self.backend)
            self.assertEqual("idle", result["status"])
            self.assertNotIn("target_request_id", result)

    def test_only_published_goals_announce_request(self):
        events = []
        for index, kind in enumerate(("move", "hunt", "combat", "stop", "revive", "supply", "follow", "kpq")):
            publish_quick_command(self.queue, kind, str(index) * 32, 123, "session", 7, progress=events.append)
        with patch("beidou_pilot.quick_mailbox.time.sleep"), self.assertRaises(ClientError) as error:
            publish_quick_command(self.queue, "move", "a" * 32, 123, "session", 7, progress=events.append)
        self.assertEqual(error.exception.code, "mailbox_full")
        self.assertEqual(events, [{"requestId": n * 32} for n in "012"])

    def test_targeted_idle_binds_stop_and_never_retries_unconditionally(self):
        target = "0123456789abcdef" * 2
        for invalid in ("", target.upper(), target[:-1], target + "1", target + "\nkind=stop"):
            with self.subTest(invalid=invalid), self.assertRaises(ClientError) as error:
                execute(self.backend, {"action": "idle", "ifRequestId": invalid}, self.fail)
            self.assertEqual(error.exception.code, "invalid_request_id")

        def reply(_):
            fields = dict(line.split("=", 1) for line in (self.queue / "slot1.cmd").read_text().splitlines())
            self.assertEqual((fields["kind"], fields["session_id"], fields["character_id"]), ("stop", "session", "7"))
            self.assertEqual(fields["if_request_id"], target)
            self.assertNotEqual(fields["id"], target)
            (self.queue / directory / fields["id"]).write_text(content)

        request = {"action": "idle", "ifRequestId": target}
        with (
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.agent_state)),
            patch("beidou_pilot.quick_move.time.sleep", side_effect=reply),
        ):
            directory, content = "done", "ok\n"
            result = execute(self.backend, request, self.fail)
            self.assertEqual((result["status"], result["target_request_id"]), ("idle", target))
            self.assertTrue((self.queue / "done" / result["request_id"]).is_file())
            (self.queue / "slot1.cmd").unlink()
            directory, content = "rejected", "rejected=unknown_field\n"
            with self.assertRaises(ClientError) as error:
                execute(self.backend, request, self.fail)
            self.assertEqual(error.exception.code, "unknown_field")
            self.assertFalse((self.queue / "slot2.cmd").exists())

    def test_agent_move_keeps_destination_and_optional_defense_preferences(self):
        agent_state = self.agent_state
        (self.queue.parent / "targets.json").write_text(json.dumps({
            "map_id": 100, "scene_generation": 3,
            "platforms": [{"index": 5, "left": 20, "right": 30, "center": 25, "y": 30}],
            "players": [{"name": "朋友", "character_id": 123, "x": 95, "y": 100}],
        }))
        published = {}

        def publish(queue, kind, request_id, *args, **kwargs):
            published.update(kwargs)
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("ok\n")

        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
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
                    self.assertEqual({"map_id": 100, "scene_generation": 3, "avoid_damage": 1, **options},
                                     published["extra"])
            # 玩家刚进图，旧菜单还没有列出。主控会按本拍实际名单重新解析。
            for target in ("朋友", "123", "新来者"):
                self.assertEqual(quick_move(self.backend, "player", target)["status"], "arrived")
                self.assertEqual(("player", target), (published["move_kind"], published["target"]))

    def test_invalid_defense_preferences_do_not_start_movement(self):
        for options in ({"skill_id": 2001004}, {"avoid_damage": True, "skill_id": 0},
                        {"avoid_damage": True, "proximity_range": 90},
                        {"avoid_damage": True, "skill_id": 2001004, "proximity_range": -10}):
            with self.subTest(options=options), self.assertRaises(ClientError) as error:
                quick_move(self.backend, "platform", "5", **options)
            self.assertEqual("invalid_combat_option", error.exception.code)

    def test_agent_move_to_portal_resolves_targets_portal(self):
        agent_state = self.agent_state
        (self.queue.parent / "targets.json").write_text(json.dumps({
            "map_id": 100, "scene_generation": 3,
            "portals": [{"index": 3, "name": "east", "x": 5, "y": 6, "label": "传送门 east"}],
        }))
        published = {}

        def publish(queue, kind, request_id, *args, **kwargs):
            published.update(kwargs)
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("ok\n")

        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(agent_state)), \
             patch("beidou_pilot.quick_move.BridgeClient") as bridge, \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            bridge.return_value.snapshot.return_value = agent_state
            self.backend.read = lambda _engine: self.observed
            result = quick_move(self.backend, "portal", "east")
        self.assertEqual("arrived", result["status"])
        self.assertEqual("portal", published["move_kind"])
        self.assertEqual("east", published["target"])

    def test_missing_manager_requires_confirmed_idle_and_release(self):
        session = dict(self.agent_state["scripts"][0], status="failed", control_released=True)
        state = {"scripts": [session], "command": {"status": "failed"}, "held_keys": []}
        with (
            patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()),
            patch("beidou_pilot.quick_move._current_context") as current,
            patch("beidou_pilot.quick_move.publish_quick_command") as publish,
        ):
            current.return_value = self.context(state)
            idle = quick_idle(self.backend)
            self.assertEqual("idle", idle["status"])
            self.assertIs(idle["manager_running"], False)
            for changes in (
                {"scripts": [dict(session, control_released=False)]}, {"scripts": [dict(session, status="pending")]},
                {"scripts": None}, {"held_keys": [37]}, {"held_keys": None}, {"command": {"status": "running"}},
            ):
                with self.subTest(changes=changes), self.assertRaises(ClientError):
                    current.return_value = self.context(state | changes)
                    quick_idle(self.backend)
            for actor in ({"id": 7}, {"id": 7, "action_idle": False}):
                current.return_value = state, self.observed, actor
                with self.assertRaises(ClientError):
                    quick_idle(self.backend)
            publish.assert_not_called()

    def test_idle_without_receiver_revokes_pending_hunt_before_claiming_success(self):
        manager = dict(self.agent_state["scripts"][0], id="b" * 32, status="completed", control_released=True,
                       return_reason="dialog_blocked", return_value={"done": True, "restart_hunt": {"character_id": 7}})
        state = {"scripts": [manager], "command": {"status": "completed"}, "held_keys": []}
        pending = self.backend.root / "workflow-resume.json"
        pending.write_text("{}")
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)):
            self.assertEqual(quick_idle(self.backend)["status"], "idle")
        self.assertFalse(pending.exists())
        self.assertEqual((self.backend.root / "state/workflow-hunt.stop").read_text(), manager["id"] + "\n")

    def test_stop_after_lease_release_requires_the_exact_restart_offer(self):
        session = "b" * 32
        hunt = {"character_id": 7, "request_id": "c" * 32, "map_id": 100, "management": "hunt:0:" + "b" * 16,
                "avoid_damage": True}
        manager = self.agent_state["scripts"][0]
        manager.update(id=session, status="completed", reason="script_returned", control_released=True,
                       return_reason="agent_handoff", return_value={"character_id": 7, "done": True,
                       "command_handoff": True, "restart_hunt": hunt})
        self.agent_state.update(command={"status": "completed"}, held_keys=[])
        offer = self.backend.root / "state/workflow-hunt.json"
        offer.parent.mkdir()
        stop = offer.with_name("workflow-hunt.stop")
        identity = {"run_id": "run", "session": session, "restart_hunt": hunt}
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(self.agent_state)):
            for wrong in ({"run_id": "other"}, {"session": "a" * 32}, {"restart_hunt": hunt | {"character_id": 9}}):
                offer.write_text(json.dumps(identity | wrong))
                with self.assertRaises(ClientError):
                    quick_idle(self.backend)
                self.assertFalse(stop.exists())
            offer.write_text(json.dumps(identity))
            with self.assertRaises(ClientError):
                quick_idle(self.backend, if_request_id="a" * 32)
            self.assertFalse(stop.exists())
            for reason in ("agent_handoff", "advance_handoff", "dialog_blocked"):
                manager.update(return_reason=reason)
                manager["return_value"].update(session=session, command_handoff=reason != "dialog_blocked")
                result = quick_idle(self.backend, if_request_id=hunt["request_id"])
                self.assertEqual(result["target_request_id"], hunt["request_id"])
                self.assertEqual(stop.read_text(), session + "\n")
                stop.unlink()
            self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_targeted_stop_during_deferred_start_checks_the_new_run_and_request(self):
        state = dict(self.agent_state, scripts=[], held_keys=[], command={"status": "idle"})
        hunt = {"character_id": 7, "request_id": "c" * 32, "map_id": 100, "management": "hunt:0:" + "b" * 16,
                "avoid_damage": True}
        resume = self.backend.root / "workflow-resume.json"
        data = {"run_id": "run", "source_run_id": "20270101T010203.123456789Z", "restart_hunt": hunt}
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)):
            for changed in ({"run_id": "other"}, {"restart_hunt": hunt | {"request_id": "e" * 32}}):
                resume.write_text(json.dumps(data | changed))
                with self.assertRaises(ClientError):
                    quick_idle(self.backend, if_request_id=hunt["request_id"])
                self.assertTrue(resume.exists())
            resume.write_text(json.dumps(data))
            result = quick_idle(self.backend, if_request_id=hunt["request_id"])
            self.assertEqual(result["target_request_id"], hunt["request_id"])
            self.assertFalse(resume.exists())

    def test_idle_cannot_confirm_stop_during_supply_redeem_handoff(self):
        session = "a" * 32
        manager = dict(self.agent_state["scripts"][0], id=session, status="completed", control_released=True,
                       return_reason="agent_handoff", return_value={"operation": {"kind": "redeem"}})
        state = {"scripts": [manager], "command": {"status": "completed"}, "held_keys": []}
        wake = self.queue.parent / "agent-operation.request"
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)):
            wake.write_text(session + "\n")
            with self.assertRaises(ClientError) as error:
                quick_idle(self.backend)
            self.assertEqual("idle_not_confirmed", error.exception.code)
            self.assertEqual(wake.read_text(), session + "\n")
            wake.write_text("b" * 32 + "\n")
            self.assertFalse(quick_idle(self.backend)["manager_running"])

    def test_idle_fences_only_pending_reward_for_the_last_released_manager(self):
        session = "d" * 32
        manager = dict(self.agent_state["scripts"][0], id=session, status="completed", control_released=True,
                       return_reason="reward_handoff", return_value={"character_id": 7, "session": session})
        state = {"scripts": [manager], "command": {"status": "completed"}, "held_keys": []}
        wake = self.queue.parent / "reward.request"
        stop = self.queue.parent / "reward.stop"
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move._current_context", return_value=self.context(state)), \
             patch("beidou_pilot.quick_move.publish_quick_command") as publish:
            for signal in (None, "e" * 32 + "\n"):
                if signal:
                    wake.write_text(signal)
                self.assertFalse(quick_idle(self.backend)["manager_running"])
                self.assertFalse(stop.exists())
            wake.write_text(session + "\n")
            with self.assertRaises(ClientError) as error:
                quick_idle(self.backend, if_request_id="a" * 32)
            self.assertEqual(error.exception.code, "target_changed")
            self.assertFalse(stop.exists())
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
