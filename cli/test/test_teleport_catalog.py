"""超级传送只读计划：菜单、直达、原生有向余程与不可用结果。"""

import json
import unittest
from unittest.mock import Mock, patch

from beidou_pilot.cli import dispatch, main, parser
from beidou_pilot.errors import ClientError
from beidou_pilot.teleport_catalog import DESTINATIONS, destination_for, teleport_plan


def report(start, goal, legs=None, status="ok", error=None):
    return {
        "source": "native_world_map",
        "start": start,
        "goal": goal,
        "status": status,
        "error": error,
        "legs": legs or [],
    }


def leg(start, goal):
    return {"from": start, "to": goal, "portal": "east00", "portal_at": [[1400, 300]], "receiver_at": []}


class TeleportCatalogTest(unittest.TestCase):
    def test_cli_offline_directory_does_not_require_container(self):
        with patch.dict("os.environ", {"RUN_ID": ""}), patch("builtins.print") as output:
            for goal, status in [(101000000, "ok"), (101000001, "unavailable")]:
                self.assertEqual(0, main(["quick", "teleport", "plan", "--to", str(goal), "--json"]))
                self.assertEqual(status, json.loads(output.call_args.args[0])["data"]["status"])

    def test_enabled_rows_and_zero_based_menu_links(self):
        self.assertEqual(73, len(DESTINATIONS))
        self.assertEqual(72, len({d.map_id for d in DESTINATIONS}))
        for page, (category, count) in enumerate((("boss", 8), ("leveling", 19), ("town", 37), ("activity", 9))):
            rows = [d for d in DESTINATIONS if d.category == category]
            self.assertEqual([(page, i) for i in range(count)], [(d.category_index, d.index) for d in rows])
            for d in rows:
                self.assertIn("00422c2ec4ccd915f71bbeaf6e38549dbe14efda", d.source)
                self.assertIn("scripts-zh-CN/BeiDouSpecial/万能传送.js", d.source)
        self.assertIsNone(destination_for(910000000))  # 传送自由是主菜单的另一项
        self.assertIsNone(destination_for(109080010))  # 注释掉的活动项不能占用链接号
        samples = [
            (211042300, 2, "扎昆入口", "扎昆BOSS", 380000),
            (600020300, 12, "机械蜘蛛洞穴", "狼蛛洞穴", 2680),
            (930000010, 36, "森林入口", "森林入口", 1000),
            (109040001, 1, "向高地<第1阶段>", "高地跳跳", 0),
            (101000100, 8, "忍苦树林（一层）", "忍苦跳跳", 10),
        ]
        for map_id, index, name, label, price in samples:
            point = destination_for(map_id)
            self.assertEqual((index, name, label, price), (point.index, point.name, point.label, point.price))

    def test_shared_map_uses_the_cheaper_town_choice(self):
        rows = [d for d in DESTINATIONS if d.map_id == 270000100]
        self.assertEqual([("boss", 7, 380000), ("town", 30, 10000)], [(d.category, d.index, d.price) for d in rows])
        self.assertEqual("时间神殿", destination_for(270000100).label)
        self.assertEqual(10000, teleport_plan(270000100)["candidates"][0]["price"])

    def test_direct_maps_including_instances_do_not_need_native_routes(self):
        route = Mock()
        for map_id in {d.map_id for d in DESTINATIONS}:
            result = teleport_plan(map_id, route)
            self.assertEqual("ok", result["status"])
            (candidate,) = result["candidates"]
            self.assertEqual((map_id, 0, []), (candidate["map_id"], candidate["hops"], candidate["remaining"]))
        route.assert_not_called()

    def test_cli_direct_plan_uses_neither_observation_nor_action_control(self):
        backend = Mock()
        args = parser().parse_args(["quick", "teleport", "plan", "--to", "101000000", "--json"])
        with (
            patch("beidou_pilot.cli.control") as control,
            patch("beidou_pilot.observations.NativeObserver") as observer,
        ):
            result = dispatch(backend, args)
        control.assert_not_called()
        observer.assert_not_called()
        self.assertEqual([], backend.mock_calls)
        (candidate,) = result["candidates"]
        self.assertEqual(
            ("魔法密林", 800, "town"), (candidate["destination"], candidate["price"], candidate["category"])
        )

    def test_native_legs_rank_by_hops_then_price_then_map_id(self):
        # 模拟原生路线响应，刻意让长路线更便宜。
        goal = 101000001
        routes = {
            104000000: [leg(104000000, 101000000), leg(101000000, goal)],
            101000000: [leg(101000000, goal)],
            100000000: [leg(100000000, goal)],
            101010100: [leg(101010100, goal)],
        }

        def route(start, target):
            self.assertEqual(goal, target)
            if start in routes:
                return report(start, target, routes[start])
            return report(start, target, status="no_route", error="no_route")

        args = parser().parse_args(["quick", "teleport", "plan", "--to", str(goal)])
        with (
            patch("beidou_pilot.observations.NativeObserver") as observer,
            patch("beidou_pilot.cli.control") as control,
        ):
            query = observer.return_value.route
            query.side_effect = route
            result = dispatch(Mock(), args)
        control.assert_not_called()
        starts = [call.args[0] for call in query.call_args_list]
        self.assertEqual(56, len(starts))
        self.assertEqual({d.map_id for d in DESTINATIONS if d.category in ("leveling", "town")}, set(starts))
        candidates = result["candidates"]
        self.assertEqual([101010100, 100000000, 101000000, 104000000], [c["map_id"] for c in candidates])
        self.assertEqual([1, 1, 1, 2], [c["hops"] for c in candidates])
        self.assertEqual(routes[104000000], candidates[-1]["remaining"])

    def test_no_native_route_or_unknown_target_does_not_guess(self):
        self.assertEqual("native_route_unavailable", teleport_plan(101000101)["reason"])
        for status, reason in (
            ("map_unknown", "target_map_unknown"),
            ("no_route", "no_route"),
            ("route_too_long", "route_too_long"),
        ):
            with self.subTest(reason=reason):
                result = teleport_plan(101000101, lambda a, b: report(a, b, status=status, error=reason))
                self.assertEqual({"status": "unavailable", "reason": reason, "candidates": []}, result)

    def test_native_failure_discards_partial_ranking(self):
        route = Mock(
            side_effect=[report(104040000, 10, [leg(104040000, 10)]), ClientError("native_observation_timeout", "超时")]
        )
        result = teleport_plan(10, route)
        self.assertEqual({"status": "unavailable", "reason": "native_observation_timeout", "candidates": []}, result)
        self.assertEqual(2, route.call_count)

    def test_inconsistent_legs_cannot_create_a_shortcut(self):
        for legs in (
            [],
            [{"from": 104040000, "to": 10}],
            [leg(10, 104040000)],
            [leg(104040000, 11)],
            [leg(104040000, 11), leg(12, 10)],
        ):
            with self.subTest(legs=legs):
                result = teleport_plan(10, lambda a, b: report(a, b, legs))
                self.assertEqual("invalid_native_route", result["reason"])
