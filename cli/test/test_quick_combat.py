"""Web 快捷战斗提交与终态契约。"""

import contextlib
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.backend import ClientError
from beidou_pilot.client_actions import execute
from beidou_pilot.quick_combat import quick_combat


class QuickCombatTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.queue = Path(self.tmp.name) / "bot" / "queue"
        (self.queue / "done").mkdir(parents=True)
        (self.queue / "rejected").mkdir()
        self.backend = SimpleNamespace(root=Path(self.tmp.name), name="beidou", instance="default")
        self.agent_state = {
            "instance_id": "instance", "run_id": "run", "scene_generation": 3,
            "scripts": [{"status": "running", "id": "session",
                         "module_root": "Z:\\opt\\beidou-pilot\\bot",
                         "modules": [{"name": "lib.agent.manager"}]}],
            "character": {"id": 7, "x": 10, "y": 20}, "map_id": 100, "ready": True,
        }
        self.observed = {"instance_id": "instance", "native_values_valid": True,
                         "character": {"id": 7}, "map_id": 100, "map_checksum_valid": True}

    def context(self):
        return self.agent_state, self.observed, {"id": 7}

    def run_combat(self, result: str, *, request=None, final=None, **kwargs):
        calls = []

        def publish(queue, kind, request_id, *args, **publish_kwargs):
            calls.append((kind, publish_kwargs))
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text(result + "\n")

        with patch("beidou_pilot.control.control", side_effect=AssertionError("不能争抢动作锁")), \
             patch("beidou_pilot.quick_combat._current_context", return_value=self.context()), \
             patch("beidou_pilot.quick_combat.BridgeClient") as bridge, \
             patch("beidou_pilot.quick_combat.publish_quick_command", side_effect=publish):
            bridge.return_value.snapshot.return_value = final or self.agent_state
            merged = {"mode": "area_continuous", "half_width": 200, "half_height": 120}
            merged.update(kwargs)
            if request is not None:
                events = []
                result_value = execute(self.backend, request, events.append)
                self.assertIn("已受理", events[0]["message"])
            else:
                result_value = quick_combat(self.backend, **merged)
        return calls, result_value

    def test_area_combat_publishes_region_around_character(self):
        self.agent_state["scripts"][0]["modules"].append({"name": "lib.agent.scheduler"})
        calls, result = self.run_combat("ok")
        self.assertEqual("cleared", result["status"])
        kind, kwargs = calls[0]
        self.assertEqual("combat", kind)
        self.assertEqual({
            "mode": "area_continuous", "map_id": 100, "scene_generation": 3,
            "region_left": -190, "region_top": -100, "region_right": 210, "region_bottom": 140,
        }, kwargs["extra"])

    def test_final_completed_controller_without_wakeup_cannot_receive_combat(self):
        previous = dict(self.agent_state["scripts"][0], status="completed", control_released=True,
                        reason="script_returned", return_reason="agent_handoff",
                        return_value={"done": True, "command_handoff": True, "character_id": 7})
        final = dict(self.agent_state, scripts=[previous])
        with self.assertRaises(ClientError) as error:
            self.run_combat("ok", final=final)
        self.assertEqual(error.exception.code, "input_busy")
        self.assertFalse(list((self.queue / "done").iterdir()))

    def test_dev_skill_proxy_is_forwarded(self):
        calls, _ = self.run_combat("ok", half_width=64, half_height=32, skill_id=4001002, proximity_range=90)
        extra = calls[0][1]["extra"]
        self.assertEqual(64, extra["region_right"] - 10)
        self.assertEqual(4001002, extra["skill_id"])
        self.assertEqual(90, extra["proximity_range"])

    def test_template_ids_bind_both_area_modes_to_current_map(self):
        for mode in ("area_continuous", "area_single"):
            with self.subTest(mode=mode):
                request = {"action": "combat", "mode": mode, "halfWidth": 200, "halfHeight": 120,
                           "mobIds": "100100,2147483647", "mapId": 100}
                calls, result = self.run_combat("ok", request=request)
                if mode == "area_continuous":
                    self.assertIn("所选类型", result["message"])
                extra = calls[0][1]["extra"]
                self.assertEqual(mode, extra["mode"])
                self.assertEqual("100100,2147483647", extra["mob_ids"])
                self.assertEqual(100, extra["map_id"])
                self.assertNotIn("object_ids", extra)

    def test_malformed_and_incompatible_templates_are_rejected(self):
        for options in (
            {"mob_ids": ""},
            {"mob_ids": "1,1"},
            {"mob_ids": "1,"},
            {"mob_ids": "１"},
            {"mob_ids": "1", "mode": "objects", "object_ids": "10"},
            {"mob_ids": "1", "object_ids": "10"},
            {"mob_ids": "1", "proximity_range": 40, "skill_id": 1001004},
        ):
            with self.subTest(options=options), self.assertRaises(ClientError) as error:
                self.run_combat("ok", **options)
            self.assertEqual("invalid_mob_ids", error.exception.code)

    def test_changed_map_never_publishes_selected_types(self):
        for options in (
            {"target_map_id": 101},
            {"final": {**self.agent_state, "map_id": 101}},
            {"final": {**self.agent_state, "ready": False}},
        ):
            with self.subTest(options=options), self.assertRaises(ClientError) as error:
                self.run_combat("ok", mob_ids="100101", **options)
            self.assertEqual("map_changed", error.exception.code)
        self.assertFalse(list((self.queue / "done").glob("*")))

    def test_unfiltered_combat_requires_the_same_live_scene(self):
        for options in ({}, {"mode": "objects", "object_ids": "7"}):
            for change in ({"scene_generation": 4}, {"map_id": 101}, {"ready": False}, {"character": {"id": 8}}):
                with self.subTest(options=options, change=change), self.assertRaises(ClientError):
                    self.run_combat("ok", final=self.agent_state | change, **options)
        self.assertFalse(list((self.queue / "done").glob("*")))

    def test_objects_mode_requires_and_forwards_ids(self):
        calls, _ = self.run_combat("ok", mode="objects", object_ids="7,9")
        extra = calls[0][1]["extra"]
        self.assertEqual("objects", extra["mode"])
        self.assertEqual("7,9", extra["object_ids"])
        self.assertNotIn("region_left", extra)
        with self.assertRaises(ClientError) as error:
            quick_combat(self.backend, mode="objects")
        self.assertEqual("invalid_object_ids", error.exception.code)

    def test_explicit_skill_is_independent_of_dev_range(self):
        calls, result = self.run_combat("ok", mode="objects", object_ids="7", skill_id=4001344)
        self.assertEqual({"mode": "objects", "object_ids": "7", "skill_id": 4001344,
                          "map_id": 100, "scene_generation": 3},
                         calls[0][1]["extra"])
        self.assertIn("所选目标", result["message"])
        with self.assertRaisesRegex(ClientError, "走出选怪区域"):
            self.run_combat("rejected=target_left_region")
        with self.assertRaisesRegex(ClientError, "技能 ID"):
            quick_combat(self.backend, skill_id=0)

    def test_failed_goal_surfaces_reason(self):
        with self.assertRaises(ClientError) as error:
            self.run_combat("rejected=need_escape")
        self.assertEqual("need_escape", error.exception.code)
        with self.assertRaisesRegex(ClientError, "生命值不足") as error:
            self.run_combat("rejected=hp_insufficient")
        self.assertEqual("hp_insufficient", error.exception.code)
        with self.assertRaises(ClientError) as error:
            self.run_combat("rejected=mp_insufficient")
        self.assertEqual("mp_insufficient", error.exception.code)
        self.assertIn("魔力不足", str(error.exception))
        with self.assertRaisesRegex(ClientError, "技能资源和桥版本"):
            self.run_combat("rejected=skill_resource_unavailable")

    def test_unidentified_script_is_rejected(self):
        probe = {"scripts": [{"status": "running", "id": "session", "modules": [{"name": "lib.world"}]}]}
        with patch("beidou_pilot.control.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_combat._current_context",
                   return_value=(probe, self.observed, {"id": 7})), \
             patch("beidou_pilot.quick_combat.publish_quick_command") as publish:
            with self.assertRaises(ClientError) as error:
                quick_combat(self.backend)
            self.assertEqual("input_busy", error.exception.code)
            publish.assert_not_called()


if __name__ == "__main__":
    unittest.main()
