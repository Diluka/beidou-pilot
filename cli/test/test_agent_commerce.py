"""把真实主控交接、CLI 参数和商店回读串起来；只替换客户端观察与原生派发。"""

import itertools
from unittest.mock import patch

from beidou_pilot import shop
from beidou_pilot.agent_operation import _arguments, _receipt, poll
from beidou_pilot.cli import dispatch, parser
from beidou_pilot.errors import ClientError
from beidou_pilot.supply_supervisor import SupplyRequest, SupplySupervisorError

from .test_agent_operation import AgentOperationCase, BUY, SESSION
from .test_shop import DOMINATOR_FINGERPRINT, FakeBackend, IDENTITY, SUBJECT_FINGERPRINT, snapshot


SALE = {"kind": "shop_sell", "npc_id": 123, "item_id": 4000000, "slot": 3, "count": 5, "max_proceeds": 50}
GEAR_SALE = {
    **SALE,
    "kind": "shop_sell_equipment",
    "item_id": 1060013,
    "count": 1,
    "subject_fingerprint": SUBJECT_FINGERPRINT,
    "dominator_slot": -6,
    "dominator_fingerprint": DOMINATOR_FINGERPRINT,
}
GEAR_BUY = {
    "kind": "shop_buy_equipment",
    "npc_id": 123,
    "item_id": 1060013,
    "destination_slot": -6,
    "current_fingerprint": DOMINATOR_FINGERPRINT,
    "unit_price": 150,
    "mesos_reserve": 850,
}


def gear(slot, ref, fingerprint=SUBJECT_FINGERPRINT):
    return {
        "inventory_type": 1,
        "item_id": 1060013 if slot > 0 else 1060014,
        "quantity": 1,
        "slot": slot,
        "equipment": {"object_ref": ref, "ordinary": True, "body_slots": [-6], "instance_fingerprint": fingerprint},
    }


class AgentCommerceTest(AgentOperationCase):
    def setUp(self):
        super().setUp()
        self.handoff.update(operation=GEAR_BUY, resume={"kind": "supply", "npc": 123, "target": 100})
        scene = {"instance_id": "instance", "scene_generation": 6}
        offer = {"item_id": 1060013, "index": 1, "bundle_quantity": 1, "raw_price": 150, "unit_price": 150}
        offer["body_slots"] = [-6]
        self.shop = snapshot(**scene, npc_id=123, buy_items=[offer])
        self.backend = FakeBackend(self.shop)
        self.backend.character.update(scene, character_id=7)
        self.bag = {
            **scene,
            "items": [gear(3, "existing")],
            "equipped": [gear(-6, "current", DOMINATOR_FINGERPRINT)],
            "capacities": {"1": 24},
        }
        self.cli = parser()
        bridge = self.enterContext(patch("beidou_pilot.bridge.BridgeClient")).return_value
        bridge.directory = self.supervisor.client_root
        self.enterContext(patch.object(shop, "BridgeClient")).return_value.snapshot.return_value = self.state
        self.enterContext(patch.object(shop, "read_inventory", side_effect=self.read_inventory))
        self.enterContext(patch.object(shop.time, "monotonic", side_effect=itertools.count(0, 1)))
        self.enterContext(patch.object(shop.time, "sleep"))
        self.native = self.enterContext(patch.object(shop, "_native_trade_request", side_effect=self.trade))

    def read_inventory(self, backend, bag, *, equipped=False):
        self.assertEqual(bag, self.handoff["operation"]["item_id"] // 1000000)
        return {**self.bag, "equipped": self.bag["equipped"] if equipped else []}

    def trade(self, backend, view, direction, item, target, count, price, *guard):
        if direction == "sell":
            self.bag["items"] = [row for row in self.bag["items"] if row["slot"] != target]
            self.backend.character["mesos"] += 10 * count
        else:
            self.bag["items"].append(gear(5, "new-copy"))
            self.backend.character["mesos"] -= 150
        return {
            **IDENTITY,
            "character_id": 7,
            "instance_id": "instance",
            "run_id": "run",
            "scene_generation": 6,
            "quote": 10 if direction == "sell" else 150,
        }

    def run_cli(self, args, timeout):
        response = super().run_cli(args, timeout)
        if args[:2] not in (["shop", "buy"], ["shop", "sell"]):
            return response
        try:
            self.response = {"ok": True, "data": dispatch(self.backend, self.cli.parse_args(args))}
        except ClientError as error:
            self.response = {"ok": False, "error": {"code": error.code, "details": error.details}}
        return self.response

    def test_bought_instance_is_the_unique_new_copy_not_the_existing_one(self):
        self.assertTrue(poll(self.supervisor))
        self.native.assert_called_once()
        self.assertEqual(self.native.call_args.args[2:7], ("buy", 1060013, 1, 1, 150))
        result = self.resumes[0]["result"]
        self.assertEqual((result["status"], result["slot"], result["object_ref"]), ("bought", 5, "new-copy"))
        self.assertEqual(result["fingerprint"], SUBJECT_FINGERPRINT)
        self.assertEqual((result["mesos_after"], result["shop"]["npc_id"]), (850, 123))
        self.assertEqual(self.fence()["status"], "completed")

    def test_whole_stack_sale_confirms_one_slot_and_total_price(self):
        self.handoff["operation"] = SALE
        self.bag["items"] = [{"slot": slot, "inventory_type": 4, "item_id": 4000000, "quantity": 5} for slot in (3, 4)]
        self.assertTrue(poll(self.supervisor))
        self.native.assert_called_once()
        self.assertEqual(self.native.call_args.args[2:], ("sell", 4000000, 3, 5, 50, None, None, None))
        result = self.resumes[0]["result"]
        self.assertEqual(
            (result["status"], result["slot"], result["proceeds"], result["quantity_after"]), ("sold", 3, 50, 5)
        )
        self.assertEqual((result["mesos_after"], result["shop"]["npc_id"]), (1050, 123))

    def test_full_material_slot_is_sold_once_with_remaining_proceeds_limit(self):
        self.handoff["operation"] = {**SALE, "count": 200, "max_proceeds": 2000}
        self.bag["items"] = [{"slot": 3, "inventory_type": 4, "item_id": 4000000, "quantity": 200}]
        self.assertTrue(poll(self.supervisor))
        self.native.assert_called_once()
        self.assertEqual(self.native.call_args.args[2:7], ("sell", 4000000, 3, 200, 2000))
        result = self.resumes[0]["result"]
        self.assertEqual((result["status"], result["proceeds"], result["quantity_after"]), ("sold", 2000, 0))

    def test_equipment_sale_transmits_both_guards_and_preserves_proof(self):
        self.handoff["operation"] = {**GEAR_SALE, "max_proceeds": 0xFFFFFFFF}
        self.handoff["resume"]["sale_proof"] = "1-" + SUBJECT_FINGERPRINT
        self.assertTrue(poll(self.supervisor))
        self.native.assert_called_once()
        self.assertEqual(
            self.native.call_args.args[2:],
            ("sell", 1060013, 3, 1, 0xFFFFFFFF, SUBJECT_FINGERPRINT, -6, DOMINATOR_FINGERPRINT),
        )
        self.assertEqual(self.resumes[0]["resume"], self.handoff["resume"])
        self.assertEqual(self.resumes[0]["result"]["proceeds"], 10)

    def test_changed_dominator_rejection_returns_control_without_replay(self):
        self.handoff["operation"] = GEAR_SALE
        self.native.side_effect = ClientError("shop_sale_dominator_changed", "已换装")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["status"], "rejected")
        self.assertIn("shop", self.resumes[0]["result"])
        self.assertFalse(poll(self.supervisor))
        self.native.assert_called_once()

    def test_proceeds_limit_is_an_explicit_skip_not_a_sale(self):
        self.handoff["operation"] = GEAR_SALE
        self.native.side_effect = ClientError(
            "shop_action_rejected", "金额超限", {"reason": "shop_sell_proceeds_limit"}
        )
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["status"], "rejected")
        self.assertEqual(self.resumes[0]["result"]["reason"], "shop_sell_proceeds_limit")
        self.native.assert_called_once()

    def test_changed_stack_or_shop_never_dispatches(self):
        self.handoff["operation"] = {**SALE, "item_id": 2010000}
        row = {"inventory_type": 2, "item_id": 2010000, "quantity": 5, "slot": 3}
        self.bag["items"] = [row]
        for target, changes in (
            (row, {"quantity": 6}),
            (row, {"quantity": 4}),
            (row, {"slot": 2}),
            (self.bag, {"items": [row, {**row, "item_id": 2010001}]}),
            (self.shop, {"npc_id": 999}),
            (self.shop, {"busy": None}),
            (self.bag, {"scene_generation": 7}),
        ):
            with self.subTest(changes=changes), patch.dict(target, changes), self.assertRaises(ClientError):
                dispatch(self.backend, self.cli.parse_args(_arguments(self.handoff["operation"], SESSION)))
        self.native.assert_not_called()

    def test_purchase_requires_slot_current_gear_current_quote_space_and_reserve(self):
        for target, changes in (
            (self.shop, {"npc_id": 999}),
            (self.shop["buy_items"][0], {"unit_price": 151}),
            (self.shop["buy_items"][0], {"bundle_quantity": 2}),
            (self.shop["buy_items"][0], {"body_slots": []}),
            (self.shop["buy_items"][0], {"body_slots": [-5, -6]}),
            (self.shop["buy_items"][0], {"body_slots": [-5]}),
            (self.bag, {"capacities": {"1": 1}, "items": [gear(1, "existing")]}),
            (self.bag, {"equipped": []}),
            (self.bag, {"equipped": [gear(-6, "different")]}),
            (self.backend.character, {"mesos": 999}),
            (self.backend.character, {"character_id": 8}),
        ):
            with self.subTest(changes=changes), patch.dict(target, changes), self.assertRaises(ClientError):
                dispatch(self.backend, self.cli.parse_args(_arguments(GEAR_BUY, SESSION)))
        self.native.assert_not_called()
        self.handoff["operation"] = {**GEAR_BUY, "mesos_reserve": 0}
        self.backend.character["mesos"] = 150
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["mesos_after"], 0)

    def test_ambiguous_new_equipment_does_not_resume_or_replay(self):
        def changed(*args):
            sent = self.trade(*args)
            self.bag["items"].append({**gear(6, "unexpected"), "item_id": 1060001})
            return sent

        self.native.side_effect = changed
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.native.assert_called_once()
        self.assertFalse(self.resumes)

    def test_missing_sale_money_after_slot_clears_never_resumes(self):
        self.handoff["operation"] = {**SALE, "item_id": 2010000}
        self.bag["items"] = [{"slot": 3, "inventory_type": 2, "item_id": 2010000, "quantity": 5}]

        def missing_money(*args):
            sent = self.trade(*args)
            self.backend.character["mesos"] = 1000
            return sent

        self.native.side_effect = missing_money
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.native.assert_called_once()
        self.assertFalse(self.resumes)

    def test_purchase_must_preserve_old_instances_and_identify_new_item(self):
        existing, added = gear(3, "existing"), gear(5, "new-copy")
        for items in (
            [gear(3, "changed"), added],
            [existing, gear(5, "existing")],
            [existing, gear(5, "new-copy", "")],
            [existing, gear(5, "")],
            [existing, {**added, "equipment": {**added["equipment"], "body_slots": [-5]}}],
        ):

            def changed(*args):
                sent = self.trade(*args)
                self.bag["items"] = items
                return sent

            with self.subTest(items=items), self.assertRaises(ClientError) as failure:
                self.bag["items"] = [existing]
                self.backend.character["mesos"] = 1000
                self.native.side_effect = changed
                dispatch(self.backend, self.cli.parse_args(_arguments(GEAR_BUY, SESSION)))
            self.assertEqual(failure.exception.code, "shop_trade_not_confirmed")

    def test_agent_does_not_bypass_guarded_paths(self):
        for operation in (
            {**BUY, "item_id": 1060013},
            {**GEAR_BUY, "item_id": 2000000},
            {**GEAR_BUY, "current_fingerprint": "X" * 32},
            {**GEAR_BUY, "mesos_reserve": False},
            {**GEAR_BUY, "destination_slot": -52},
            {**SALE, "item_id": 1060013},
            {**SALE, "item_id": 3010001},
            {**SALE, "max_proceeds": 0},
            {**GEAR_SALE, "count": 2},
            {**GEAR_SALE, "dominator_slot": 1},
            {**GEAR_SALE, "subject_fingerprint": 123},
            {**GEAR_SALE, "dominator_fingerprint": "a" * 31},
        ):
            with self.subTest(operation=operation), self.assertRaises(SupplySupervisorError):
                _arguments(operation, SESSION)

    def test_partial_cli_guards_never_silently_fall_back_to_plain_buy_or_sell(self):
        for args in (
            ["buy", "1060013", "--destination-slot", "-6"],
            ["buy", "1060013", "--current-fingerprint", DOMINATOR_FINGERPRINT, "--mesos-reserve", "0"],
            ["sell", "4000000", "--expect-npc", "123", "--slot", "3"],
            ["sell", "1060013", "--expect-npc", "123", "--slot", "3", "--max-proceeds", "50"],
        ):
            with self.subTest(args=args), self.assertRaises(ClientError) as error:
                dispatch(self.backend, self.cli.parse_args(["shop", *args]))
            self.assertEqual(error.exception.code, "usage")
        self.native.assert_not_called()

    def test_host_rejects_mismatched_success_receipt(self):
        request = SupplyRequest(SESSION, "agent-operation", self.handoff["created_ms"], "run", "instance", 7)
        self.handoff["operation"] = GEAR_SALE
        self.assertTrue(poll(self.supervisor))
        for changes in (
            {"npc_id": 999},
            {"slot": 2, "inventory_slot": 2},
            {"quantity_after": 1},
            {"slot_quantity_before": 2},
            {"slot_quantity_after": 1},
            {"mesos_after": 1011},
            {"shop_quote": 51, "actual_total_price": 51, "mesos_after": 1051},
        ):
            with (
                self.subTest(changes=changes),
                patch.dict(self.response["data"], changes),
                self.assertRaises(SupplySupervisorError),
            ):
                _receipt(self.response, self.handoff, request)

    def test_purchase_receipt_must_identify_the_new_equipment(self):
        request = SupplyRequest(SESSION, "agent-operation", self.handoff["created_ms"], "run", "instance", 7)
        self.assertTrue(poll(self.supervisor))
        for changes in (
            {"object_ref": None},
            {"fingerprint": ""},
            {"slot": 6},
            {"mesos_before": 999, "mesos_after": 849},
            {"slot_quantity_after": True},
        ):
            with (
                self.subTest(changes=changes),
                patch.dict(self.response["data"], changes),
                self.assertRaises(SupplySupervisorError),
            ):
                _receipt(self.response, self.handoff, request)
