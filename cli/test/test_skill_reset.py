"""原版洗点入口：按目标等级单点推进，未决付款或用卷不重放。"""

import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from beidou_pilot import skill_reset as reset
from beidou_pilot.cli import dispatch, parser
from beidou_pilot.errors import ClientError


class ResetContract(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.pending = root / "bot/skill-reset.pending"
        self.actor = {"id": 7, "job": 400, "hp": 50, "skill_points": 0}
        self.bridge = self.enterContext(patch.object(reset, "BridgeClient")).return_value
        self.bridge.snapshot.return_value = {
            "run_id": "run",
            "instance_id": "gui",
            "map_id": 100,
            "ready": True,
            "character": self.actor,
            "held_keys": [],
            "scripts": [],
            "command": {"status": "completed"},
        }
        self.levels = {"4000001": {"level": 2}, "4001003": {"level": 1}}
        self.backend = SimpleNamespace(
            root=root,
            name="beidou",
            instance="default",
            runtime=SimpleNamespace(character_id=7),
            read=lambda _: {"skills": self.levels, "character_id": 7, "skills_complete": True, "scene_generation": 3},
        )
        self.stock = [{"item_id": 5050001, "quantity": 1, "slot": 1}]
        self.enterContext(
            patch.object(
                reset,
                "read_inventory",
                return_value={"items": self.stock, "checksums_valid": True, "scene_generation": 3},
            )
        )
        self.buy = self.enterContext(patch.object(reset.reset_purchase, "checkout", side_effect=self.purchase))
        self.remove = reset._Label(b"\x01", b"\x01\x00")
        self.add = reset._Label(b"\x01", b"\x00\x01")
        self.reference = self.enterContext(patch.object(reset, "_references", return_value=(self.remove, self.add)))
        self.enterContext(patch.object(reset, "_panel", return_value={"buttons": [{"control_id": 1, "enabled": True}]}))
        self.enterContext(patch.object(reset, "_picture", return_value=b""))
        self.label = self.enterContext(
            patch.object(reset, "_label", side_effect=lambda page, y, offset: self.add if y == 97 else self.remove)
        )
        self.enterContext(patch.object(reset, "_choose"))
        self.bag = self.enterContext(patch.object(reset, "prepare_slot")).return_value
        self.bag.close.return_value.reached.return_value = True
        self.click = self.enterContext(patch.object(reset.ui, "click_control", side_effect=self.use))

    def purchase(self, backend, *, item_id):
        self.assertEqual(json.loads(self.pending.read_text())["step"], "buy")
        self.assertFalse(self.stock)
        self.stock.append({"item_id": item_id, "quantity": 1, "slot": 2})
        return {"status": "delivered", "price": 2400}

    def use(self, backend, win, button):
        self.assertEqual(button, 1)
        self.assertEqual(json.loads(self.pending.read_text())["step"], "transfer")
        self.stock.clear()
        self.levels["4000001"]["level"] -= 1
        self.levels["4001003"]["level"] += 1

    def apply(self, *, buy=True, leave=0):
        return reset.transfer(self.backend, 7, 4000001, 4001003, leave=leave, buy=buy)

    def test_stages_for_same_branch_only(self):
        for stage, job in enumerate((400, 420, 421, 422), 1):
            self.assertEqual(reset._stage(422, job * 10000, job * 10000 + 1), stage)
        for src, dst in ((4000001, 4000001), (4100000, 4100001), (4000001, 4200001), (5050000, 5050001)):
            with self.assertRaises(ClientError):
                reset._stage(422, src, dst)

    def test_entry_keeps_absolute_target_and_opt_in(self):
        args = parser().parse_args(["skill-reset", "4000001", "4001003", "--leave", "1", "--character-id", "7"])
        with patch.object(reset, "transfer") as transfer:
            dispatch(self.backend, args)
        transfer.assert_called_once_with(self.backend, 7, 4000001, 4001003, leave=1, buy=False)

    def test_existing_then_buy_missing_and_skip_finished(self):
        result = self.apply()
        self.assertEqual(
            (result["source_level"], result["target_level"], result["confirmed"], result["spent"]), (0, 3, 2, 2400)
        )
        self.assertEqual(self.apply()["confirmed"], 0)
        self.buy.assert_called_once_with(self.backend, item_id=5050001)
        self.assertEqual(self.click.call_count, 2)
        self.reference.assert_called_once()
        self.assertFalse(self.pending.exists())

    def test_no_purchase_without_explicit_authorization(self):
        with self.assertRaises(ClientError) as caught:
            self.apply(buy=False)
        self.assertEqual(caught.exception.details["confirmed"], 1)
        self.buy.assert_not_called()

    def test_wrong_role_and_swapped_preview_do_not_confirm(self):
        with self.assertRaises(ClientError):
            reset.transfer(self.backend, 8, 4000001, 4001003, leave=0, buy=True)
        self.label.side_effect = [self.remove, self.add]
        with self.assertRaises(ClientError) as caught:
            self.apply()
        self.assertEqual(caught.exception.code, "reset_mismatch")
        self.buy.assert_not_called()
        self.click.assert_not_called()

    def test_rejection_distinct_from_unknown_checkout(self):
        self.stock.clear()
        for code in ("reset_purchase_rejected", "reset_purchase_unconfirmed"):
            self.buy.side_effect = ClientError(code, "商城")
            with self.assertRaises(ClientError) as caught:
                self.apply()
            self.assertEqual(caught.exception.code, code)
            self.assertEqual(self.pending.exists(), code == "reset_purchase_unconfirmed")
        with self.assertRaises(ClientError) as blocked:
            self.apply()
        self.assertEqual(blocked.exception.code, "reset_pending")
        self.assertEqual(self.buy.call_count, 2)

    def test_lost_confirmation_receipt_never_submits_twice(self):
        self.click.side_effect = ClientError("input_unknown", "已尝试")
        with self.assertRaises(ClientError):
            self.apply()
        with self.assertRaises(ClientError) as blocked:
            self.apply()
        self.assertEqual(blocked.exception.code, "reset_pending")
        self.click.assert_called_once()
        self.buy.assert_not_called()
