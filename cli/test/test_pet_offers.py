"""开发服宠物商城报价合同；不启动客户端，不依赖私有截图或账号。"""

import os
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cashshop, pet_offers
from beidou_pilot.errors import ClientError
from test.test_cashshop import item, state


class PetOffers(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev"))
        self.backend = Mock()
        self.backend.runtime.character_id = 42
        self.backend.runtime.run_id = "run"
        self.field = {
            "ready": True,
            "instance_id": "gui",
            "run_id": "run",
            "pid": 51,
            "scene_generation": 2,
            "map_id": 10000,
            "character": {"id": 42},
            "scripts": [],
            "held_keys": [],
            "command": {"status": "idle"},
        }
        self.bridge = Mock()
        self.bridge.snapshot.side_effect = lambda: self.field.copy()
        self.enterContext(patch.object(cashshop, "_bridge", return_value=self.bridge))
        self.care = {
            "character_id": 42,
            "inventory_complete": True,
            "pets": [],
            "active_count": 0,
            "equipment": {},
        }
        common = {"native_values_valid": True, "instance_id": "gui", "scene_generation": 2}
        self.actor = dict(common, character_id=42, action_idle=True, pet_care=self.care)
        self.bag = dict(
            common, checksums_valid=True, unavailable=[], capacities={"1": 9, "5": 1}, items=[], equipped=[]
        )
        self.backend.read.side_effect = lambda name, *_: {"character": self.actor, "inventory": self.bag}[name]
        self.locker = {"complete": True, "character_id": 42, "items": []}
        self.pages = {
            (0, 0): item(item_id=5000066, sn=60000104, price=5800),
            (0, 1): item(item_id=5000003, sn=60000003, price=5100),
            (1, 0): item(item_id=1812000, sn=60100000, price=2400),
            (1, 1): item(item_id=1802014, sn=60100005, price=2400),
        }
        self.category, self.sub, self.page = 1, 0, 0
        self.disabled = set()
        self.open = self.enterContext(patch.object(cashshop, "open_shop", side_effect=self.open_shop))
        self.close = self.enterContext(patch.object(cashshop, "close_shop", side_effect=self.close_shop))
        self.enterContext(patch.object(cashshop, "_observe", side_effect=self.observe))
        self.click = self.enterContext(patch.object(cashshop, "_click", side_effect=self.click_tab))
        self.key = self.enterContext(patch.object(cashshop.win32_input, "cashshop_key", side_effect=self.next_page))
        self.enterContext(patch.object(cashshop, "_select_subcategory", side_effect=AssertionError("禁止横扫")))
        self.enterContext(patch.object(cashshop, "_select_category", side_effect=AssertionError("禁止横扫")))

    def open_shop(self, backend):
        self.field.update(ready=False, scene_generation=3, character=None)
        return {"opened": True, "already_open": False}

    def close_shop(self, backend):
        self.field.update(ready=True, scene_generation=4, character={"id": 42})
        return {"closed": True}

    def observe(self, backend):
        slot = self.pages[self.sub, self.page]
        report = state(category=self.category, subcategory=self.sub, page=self.page, items=[slot] + [None] * 9)
        report.update(
            instance_id="gui",
            client={"run_id": "run"},
            scene_generation=3,
            locker=self.locker,
            game_geometry={"width": 1280, "height": 720},
        )
        report["grid"]["window"]["buttons"][0]["enabled"] = (self.sub, self.page) not in self.disabled
        return report

    def click_tab(self, backend, x, y):
        if self.category != 6:
            self.assertEqual((x, y), (870, 110))
            self.category = 6
        else:
            self.sub = {(530, 141): 0, (577, 141): 1}[x, y]
        self.page = 0

    def next_page(self, backend, key):
        self.assertEqual(key, 0x22)
        self.page = 1 - self.page

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_quote_only_verified_offers_and_return(self):
        self.disabled.add((0, 0))
        self.pages[1, 0]["secure_value_checksum_valid"] = False
        result = pet_offers.scan(self.backend)
        self.assertEqual(
            result,
            {
                "status": "quoted",
                "character_id": 42,
                "credit": 40000,
                "offers": {
                    "5000003": {"item_id": 5000003, "sn": 60000003, "price": 5100},
                    "1802014": {"item_id": 1802014, "sn": 60100005, "price": 2400},
                },
            },
        )
        self.assertEqual(self.key.call_count, 4)
        self.close.assert_called_once_with(self.backend)

    def test_ambiguity_and_nonpositive_price(self):
        self.pages[0, 0]["item_id_candidate"] = 5000003
        self.pages[1, 0]["price_candidate"] = 0
        result = pet_offers.scan(self.backend)
        self.assertEqual(set(result["offers"]), {"1802014"})
        self.assertEqual(set(result["ambiguous_offers"]), {"60000104", "60000003"})

    def test_first_page_already_selected_needs_no_input(self):
        browser = pet_offers._Browser(self.backend)
        self.open_shop(self.backend)
        self.category, self.sub = 6, 1
        self.assertEqual(cashshop._page(next(browser.pages(1))), 0)
        self.click.assert_not_called()
        self.key.assert_not_called()
        self.close.assert_not_called()

    def test_late_page_after_lost_key_receipt_does_not_skip_an_offer(self):
        pending = False

        def send(backend, key):
            nonlocal pending
            pending = True
            raise ClientError("win32_input_not_confirmed", "未收到翻页回执")

        def observe(backend):
            nonlocal pending
            page = self.observe(backend)
            if pending:
                pending = False
                self.page = 1 - self.page
            return page

        self.key.side_effect = send
        with patch.object(cashshop, "_observe", side_effect=observe), patch.object(pet_offers.time, "sleep"):
            result = pet_offers.scan(self.backend)
        self.assertEqual(set(result["offers"]), {"5000066", "5000003", "1812000", "1802014"})
        self.assertEqual(self.key.call_count, 4)

    def test_tab_timeout_not_hidden_by_exit_error(self):
        self.click.side_effect = None
        self.close.side_effect = ClientError("cashshop_close_blocked", "离店失败")
        with patch.object(pet_offers.time, "monotonic", side_effect=range(100)), patch.object(pet_offers.time, "sleep"):
            result = pet_offers.scan(self.backend)
        self.assertEqual(result["status"], "unavailable")
        self.assertEqual(
            result["workflow"], {"step": "cashshop_category", "attempts": 1, "reason": "cashshop_not_confirmed"}
        )
        self.assertEqual(result["cleanup_error"], "cashshop_close_blocked")
        self.click.assert_called_once()
        self.key.assert_not_called()

    def test_repeated_sn_never_quoted(self):
        self.pages[0, 0]["sn_candidate"] = 60000003
        result = pet_offers.scan(self.backend)
        self.assertEqual(set(result["offers"]), {"1802014", "1812000"})
        self.assertNotIn("ambiguous_offers", result)

    def test_preflight_refusals_do_not_enter(self):
        for target, change in (
            (os.environ, {"BEIDOU_WORKBENCH_ENV": "unknown"}),
            (self.field, {"run_id": "other"}),
            (self.field, {"character": {"id": 43}}),
            (self.field, {"held_keys": [1]}),
            (self.field, {"scripts": [{"status": "running"}]}),
            (self.actor, {"action_idle": False}),
            (self.care, {"inventory_complete": False}),
            (self.care, {"character_id": 43}),
            (self.care, {"active_count": None}),
            (self.care, {"active_count": 1}),
            (self.care, {"pets": [{"item_id": 5000003}]}),
            (self.care, {"equipment": {"23": 1812001}}),
            (self.care, {"equipment": None}),
            (self.bag, {"scene_generation": 3}),
            (self.bag, {"checksums_valid": False}),
            (self.bag, {"items": [{"item_id": 1000000}]}),
            (self.bag, {"items": [{"item_id": 5000003, "inventory_type": 5}]}),
            (self.bag, {"items": [{"item_id": 1802014, "inventory_type": 1}]}),
            (self.bag, {"equipped": [{"item_id": 1812000}]}),
            (self.bag, {"items": [{"item_id": 1000000, "inventory_type": 1}]}),
            (self.bag, {"capacities": {"1": 9, "5": 0}}),
        ):
            with self.subTest(change=change), patch.dict(target, change):
                self.assertEqual(pet_offers.scan(self.backend)["status"], "unavailable")
        self.open.assert_not_called()

    def test_nonempty_and_untrusted_locker_return_without_browsing(self):
        for change, expected in (
            ({"items": [{"item_id": 5000003}]}, "stored_in_locker"),
            ({"items": [{"item_id": 1802014}]}, "unavailable"),
            ({"items": [{"item_id": 5240000}]}, "unavailable"),
            ({"character_id": 44, "items": [{"item_id": 5000003}]}, "unavailable"),
            ({"complete": False}, "unavailable"),
        ):
            with self.subTest(change=change), patch.dict(self.locker, change):
                self.field["scene_generation"] = 2
                self.assertEqual(pet_offers.scan(self.backend)["status"], expected)
                self.assertEqual(self.field["scene_generation"], 4)
        self.click.assert_not_called()
        self.key.assert_not_called()

    def test_return_requires_updated_scene(self):
        def stale(backend):
            self.close_shop(backend)
            self.field["scene_generation"] = 2

        self.close.side_effect = stale
        self.assertEqual(pet_offers.scan(self.backend)["reason"], "pet_scene_changed")

    def test_stale_snapshot_wait_is_bounded_and_does_not_relax_age(self):
        self.bridge.snapshot.side_effect = ClientError("stale_bridge_state", "过期")
        with patch.object(pet_offers.time, "monotonic", side_effect=[0, 1, 3]), patch.object(pet_offers.time, "sleep"):
            self.assertEqual(pet_offers.scan(self.backend)["reason"], "stale_bridge_state")
        self.assertEqual(self.bridge.snapshot.call_count, 2)
        self.bridge.snapshot.assert_called_with()
        self.open.assert_not_called()

    def test_stale_after_idle_requires_new_idle_check(self):
        self.bridge.snapshot.side_effect = [
            self.field,
            self.field,
            ClientError("stale_bridge_state", "过期"),
            dict(self.field, held_keys=[1]),
        ]
        with patch.object(pet_offers.time, "sleep"):
            self.assertEqual(pet_offers.scan(self.backend)["reason"], "input_busy")
        self.open.assert_not_called()

    def test_unverified_layout_never_clicks(self):
        report = self.observe(self.backend)
        report["layout"]["tabs"]["left"] += 10
        with patch.object(cashshop, "_observe", return_value=report):
            self.assertEqual(pet_offers.scan(self.backend)["reason"], "cashshop_layout_unavailable")
        self.click.assert_not_called()
        self.close.assert_called_once()

    def test_changed_balance_during_paging_returns_without_quotes(self):
        def changed(backend):
            report = self.observe(backend)
            if self.page == 1:
                report["grid"]["nx_credit"] -= 1
            return report

        with patch.object(cashshop, "_observe", side_effect=changed):
            self.assertEqual(pet_offers.scan(self.backend), {"status": "unavailable", "reason": "cashshop_changed"})
        self.key.assert_called_once()
        self.close.assert_called_once()

    def test_locate_rechecks_price_in_the_current_shop(self):
        browser = pet_offers._Browser(self.backend)
        self.open_shop(self.backend)
        self.category, self.sub = 6, 1
        with patch.object(pet_offers.time, "sleep"):
            result = pet_offers._locate(browser, item_id=5000003, sn=60000003, price=5100)
        self.assertEqual(result["grid"]["items"][0], self.pages[0, 1])
        self.click.assert_called_once_with(self.backend, 530, 141)
        self.close.assert_not_called()
        with patch.object(
            pet_offers.time, "sleep", side_effect=lambda _: self.pages[0, 1].update(price_candidate=5101)
        ):
            with self.assertRaises(ClientError):
                pet_offers._locate(browser, item_id=5000003, sn=60000003, price=5100)
