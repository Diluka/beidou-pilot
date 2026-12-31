"""主控路线邮箱只读投影合同，不需要运行中的游戏。"""

import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import agent_routes
from beidou_pilot.errors import ClientError


def _route(start, goal, *, timeout):
    report = {
        "source": "native_world_map",
        "start": start,
        "goal": goal,
        "status": "no_route",
        "error": "no_route",
        "legs": [],
    }
    if start in (100, 101000000):
        report.update(
            status="ok",
            error=None,
            legs=[
                {
                    "from": start,
                    "to": goal,
                    "portal": "east00",
                    "portal_at": [[-1, 2], [3, 4]],
                    "receiver_at": [[9, 10]],
                }
            ],
        )
    return report


class AgentRoutesTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.backend = Mock(root=self.root)
        self.request = self.root / "agent-routes.request"
        self.result = self.root / "agent-routes.result"
        self.session = "a" * 32
        self.script = {
            "id": self.session,
            "status": "running",
            "module_root": "/opt/beidou-pilot/bot",
            "modules": [{"name": "lib.agent.manager"}],
        }
        self.state = {
            "instance_id": "native-1",
            "scene_generation": 4,
            "ready": True,
            "map_id": 100,
            "character": {"id": 7},
            "scripts": [self.script],
        }
        self.bridge = self.enterContext(patch.object(agent_routes, "BridgeClient")).return_value
        self.bridge.snapshot.return_value = self.state
        self.observer = self.enterContext(patch.object(agent_routes, "NativeObserver")).return_value
        self.observer.route.side_effect = _route

    def publish(self, goals="5", mode="full", lifetime=90):
        text = f"R1\tnative-1\t{self.session}\t7\t4\t100\t{int(time.time()) + lifetime}\t1\t{mode}\t{goals}\n"
        self.request.write_text(text)
        return text

    def serve(self):
        return agent_routes.serve_routes(self.backend, self.root)

    def test_preselection_only_queries_distinct_external_maps(self):
        goals = [*range(1, 50), 101000000, 101000000, 100]
        header = self.publish("\t".join(map(str, goals)), "batch")
        self.assertTrue(self.serve())
        self.assertFalse(self.serve())
        calls = self.observer.route.call_args_list
        self.assertEqual([(100, goal) for goal in goals[:50]], [call.args for call in calls])
        self.assertTrue(3 < calls[0].kwargs["timeout"] <= 20)
        text = self.result.read_text()
        self.assertTrue(text.startswith(header + "G\t1\nL\t100\t1\teast00\t-1,2;3,4\t9,10\n"))
        self.assertTrue(text.endswith("T\t101000000\t800\ttown\nG\t100\nend\n"))
        self.assertEqual(1, text.count("\nT\t"))
        self.assertEqual([], self.backend.mock_calls)

    def test_neighbor_requires_one_query_not_all_transfers(self):
        self.state["map_id"] = 104000000
        header = self.publish("104000100").replace("\t100\t", "\t104000000\t")
        self.request.write_text(header)
        ordinary = _route(100, 104000100, timeout=1)
        ordinary["start"] = ordinary["legs"][0]["from"] = 104000000
        self.observer.route.side_effect = [ordinary]
        self.assertTrue(self.serve())
        self.assertEqual(self.observer.route.call_count, 1)
        self.assertEqual(
            self.result.read_text(), header + "G\t104000100\nL\t104000000\t104000100\teast00\t-1,2;3,4\t9,10\nend\n"
        )

    def test_direct_menu_candidate_remains_available(self):
        self.publish("101000000")
        self.assertTrue(self.serve())
        self.assertIn("T\t101000000\t800\ttown\n", self.result.read_text())
        self.assertEqual(self.observer.route.call_count, 1)

    def test_quote_from_shop_back_to_current_map_uses_return_price(self):
        self.state["map_id"] = 103000000
        header = self.publish("260000000\t103000000", "quote").replace("\t100\t", "\t103000000\t")
        self.request.write_text(header)
        self.assertTrue(self.serve())
        self.assertEqual([(260000000, 103000000)], [call.args for call in self.observer.route.call_args_list])
        self.assertEqual(header + "G\t103000000\nT\t103000000\t800\ttown\nend\n", self.result.read_text())
        self.assertEqual([], self.backend.mock_calls)

    def test_quote_keeps_direct_portal_and_transfer_candidates(self):
        header = self.publish("6\t5", "quote")

        def from_shop(start, goal, *, timeout):
            if start != 6:
                return _route(start, goal, timeout=timeout)
            report = _route(100, goal, timeout=timeout)
            report["start"] = report["legs"][0]["from"] = start
            return report

        self.observer.route.side_effect = from_shop
        self.assertTrue(self.serve())
        self.assertEqual(
            header + "G\t5\nL\t6\t5\teast00\t-1,2;3,4\t9,10\nT\t101000000\t800\ttown\n"
            + "L\t101000000\t5\teast00\t-1,2;3,4\t9,10\nend\n",
            self.result.read_text(),
        )

    def test_quote_rejects_wrong_native_origin(self):
        header = self.publish("6\t101000000", "quote")
        self.observer.route.side_effect = [_route(100, 101000000, timeout=1)]
        self.assertTrue(self.serve())
        self.assertEqual(header + "error\tinvalid_native_route\n", self.result.read_text())

    def test_quote_requires_original_owner_until_publication(self):
        self.publish("6\t101000000", "quote")
        for changes in ({"map_id": 6}, {"scene_generation": 5}, {"scripts": []}):
            with self.subTest(changes=changes):
                self.bridge.snapshot.side_effect = [self.state, self.state | changes]
                self.assertFalse(self.serve())
                self.assertFalse(self.result.exists())

    def test_full_plan_projects_walk_and_all_valid_remaining_legs(self):
        header = self.publish()

        def multiple(start, goal, *, timeout):
            route = _route(start, goal, timeout=timeout)
            if start == 100:
                first = route["legs"][0]
                route["legs"] = [dict(first, to=6), dict(first, **{"from": 6})]
            return route

        self.observer.route.side_effect = multiple
        self.assertTrue(self.serve())
        self.assertEqual(57, self.observer.route.call_count)
        self.assertEqual(
            header
            + "G\t5\nL\t100\t6\teast00\t-1,2;3,4\t9,10\nL\t6\t5\teast00\t-1,2;3,4\t9,10\nT\t101000000\t800\ttown\n"
            + "L\t101000000\t5\teast00\t-1,2;3,4\t9,10\nend\n",
            self.result.read_text(),
        )

    def test_unpriced_activity_and_clipped_town_keep_ordinary_portals_only(self):
        header = self.publish("130000200\t109080000", "batch")
        self.assertTrue(self.serve())
        text = self.result.read_text()
        self.assertTrue(text.startswith(header))
        self.assertNotIn("\nT\t", text)
        self.assertEqual(2, text.count("\nL\t100\t"))

    def test_instance_direct_does_not_require_walk(self):
        header = self.publish("230040420")
        self.observer.route.return_value = _route(42, 230040420, timeout=1) | {"start": 100}
        self.observer.route.side_effect = None
        self.assertTrue(self.serve())
        self.assertEqual(header + "G\t230040420\nT\t230040420\t380000\tboss\nend\n", self.result.read_text())
        self.assertEqual(1, self.observer.route.call_count)

    def test_rejects_unknown_identity_and_stopped_or_unrelated_session(self):
        self.publish()
        for changes in (
            {"instance_id": "another"},
            {"ready": False},
            {"character": {"id": 8}},
            {"map_id": 101},
            {"scene_generation": 5},
            {"scripts": []},
            {"scripts": [self.script | {"status": "completed"}]},
            {"scripts": [self.script | {"modules": [{"name": "lib.agent.scheduler"}]}]},
        ):
            with self.subTest(changes=changes):
                self.bridge.snapshot.return_value = self.state | changes
                self.assertFalse(self.serve())
        self.observer.route.assert_not_called()
        self.assertFalse(self.result.exists())

    def test_rechecks_scene_before_publishing(self):
        self.publish("101000000")
        self.bridge.snapshot.side_effect = [self.state, self.state | {"scene_generation": 5}]
        self.assertFalse(self.serve())
        self.assertFalse(self.result.exists())

    def test_wait_for_new_sample_between_legs_does_not_repeat_route(self):
        self.publish("5\t6", "batch")
        self.bridge.snapshot.side_effect = [
            self.state,
            ClientError("stale_bridge_state", "冷启动建图"),
            self.state,
            self.state,
        ]
        self.assertTrue(self.serve())
        self.assertEqual([(100, 5), (100, 6)], [call.args for call in self.observer.route.call_args_list])
        self.assertIn("G\t6\n", self.result.read_text())

    def test_replacement_stops_ongoing_teleport_fanout(self):
        self.publish()

        def replace(start, goal, *, timeout):
            if start != 100:
                self.publish("6")
            report = _route(start, goal, timeout=timeout)
            if start == 100:
                report["legs"][0]["portal_at"] = []
            return report

        self.observer.route.side_effect = replace
        self.assertFalse(self.serve())
        self.assertEqual(2, self.observer.route.call_count)
        self.assertFalse(self.result.exists())
        self.assertTrue(self.request.read_text().endswith("\t6\n"))

    def test_rejects_invalid_or_expired_requests_before_observation(self):
        for goals in ("5", "6\t5\t4", "0\t5", "999999999\t5", "6\t0"):
            self.publish(goals, "quote")
            self.assertFalse(self.serve())
        for goals in ("0", "999999999", "return {}", "1\t2", "-5"):
            self.publish(goals)
            self.assertFalse(self.serve())
        self.publish("\t".join(map(str, range(1, 66))), "batch")
        self.assertFalse(self.serve())
        self.publish(lifetime=-1)
        self.assertFalse(self.serve())
        self.bridge.snapshot.assert_not_called()
        self.observer.route.assert_not_called()

    def test_native_timeout_is_a_terminal_error_not_a_partial_ranking(self):
        header = self.publish()
        self.observer.route.side_effect = [
            _route(42, 5, timeout=1) | {"start": 100},
            ClientError("native_observation_timeout", "超时"),
        ]
        self.assertTrue(self.serve())
        self.assertEqual(header + "error\tnative_observation_timeout\n", self.result.read_text())
        self.assertFalse(self.serve())

    def test_daemon_waits_for_a_request_then_retries_registration(self):
        def advance(_):
            if not self.request.exists():
                constructor.assert_not_called()
                self.publish("101000000")
            elif self.result.exists():
                raise KeyboardInterrupt
            elif constructor.call_count > 1:
                self.fail("未能在注册恢复后响应")

        with (
            patch.dict(os.environ, CLIENT_ROOT=str(self.root), BEIDOU_BOT_ROOT=str(self.root)),
            patch.object(
                agent_routes,
                "Backend",
                side_effect=[ClientError("container_runtime_unavailable", "未登记"), self.backend],
            ) as constructor,
            patch.object(time, "sleep", side_effect=advance),
            patch("sys.stderr"),
            self.assertRaises(KeyboardInterrupt),
        ):
            agent_routes.serve_forever()
        self.assertEqual(2, constructor.call_count)
        self.assertTrue(self.result.exists())
