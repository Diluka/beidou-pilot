"""原宠补齐仅从原生交接派发，取物与付款分权，按回图实况接续。"""

import os
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.agent_operation import _arguments, _receipt, poll
from beidou_pilot.backend import Backend, ClientError
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.cli import dispatch, parser
from beidou_pilot.control_lease import CHARACTER_ENV, TOKEN_ENV
from beidou_pilot.supply_supervisor import SupplyRequest, SupplySupervisorError
from .test_agent_operation import AgentOperationCase, SESSION


class PetFillHostTest(AgentOperationCase):
    def setUp(self):
        super().setUp()
        self.supervisor.sleep = lambda _: None
        self.management = self.supervisor.bot_root / "management.state"
        self.management.write_text("manage_pet=1\nmanage_pet_buy=1\nmanage_cash=1\n")
        self.request = SupplyRequest(SESSION, "agent-operation", self.handoff["created_ms"], "run", "instance", 7)
        self.manifest = (
            "5000015:60000002:0;1812000:60100000:0;1812001:60100004:0;1812002:60100036:0;1812003:60100038:0;"
            "1812004:60100041:0;1812005:60100042:0;1812006:60100040:0;1812007:60100064:0;1802006:60100006:0;"
        )
        self.args = ["pet", "fill-set", "--manifest", self.manifest, "--pet-id", "5000015", "--pet-instance", "18"]
        self.handoff["operation"] = {
            "kind": "pet_fill",
            "manifest": self.manifest,
            "pet_id": 5000015,
            "instance": 18,
            "buy": 1,
        }
        self.handoff["resume"] = {
            "kind": "pet",
            "purchase": True,
            "startup": {
                "phase": "pet_fill",
                "character_id": 7,
                "pet_id": 5000015,
                "instance": "18",
                "manifest": self.manifest,
                "resume_only": True,
            },
        }
        self.response["data"] = {
            "status": "partial",
            "character_id": 7,
            "pet_id": 5000015,
            "instance": 18,
            "withdrawn": 2,
            "purchased": 0,
            "spent": 0,
            "cause": "insufficient_credit",
        }
        self.after = {"scene_generation": 9}

    def test_internal_cli_only_accepts_current_lease_and_explicit_buy(self):
        with patch.dict(os.environ), self.assertRaises(ClientError):
            os.environ.pop(TOKEN_ENV, None)
            parser().parse_args(self.args)
        with patch("beidou_pilot.backend.load_runtime", return_value=SimpleNamespace(run_id="run", character_id=7)):
            backend = Backend(self.supervisor.client_root)
        with (
            self.supervisor._workflow_control(self.request),
            patch.object(BridgeClient, "snapshot", return_value=self.state),
            patch("beidou_pilot.pet_purchase.fill_set") as fill,
        ):
            command = parser().parse_args(self.args)
            for key in (TOKEN_ENV, CHARACTER_ENV, "BEIDOU_HANDOFF_FROM"):
                with self.subTest(key=key), patch.dict(os.environ, {key: "wrong"}), self.assertRaises(ClientError):
                    dispatch(backend, command)
            with self.assertRaises(ClientError):
                dispatch(backend, parser().parse_args(["pet", "offers", "--buy"]))
            fill.assert_not_called()
            dispatch(backend, command)
            fill.assert_called_once_with(backend, manifest=self.manifest, pet_id=5000015, instance=18, buy=False)
            dispatch(backend, parser().parse_args([*self.args, "--buy"]))
            fill.assert_called_with(backend, manifest=self.manifest, pet_id=5000015, instance=18, buy=True)

    def test_only_numeric_buy_and_original_zero_price_manifest(self):
        for changed in (
            {"buy": True},
            {"buy": 2},
            {"buy": "1"},
            {"instance": "18"},
            {"pet_id": 5000041},
            {"manifest": self.manifest.replace(":0;", ":500;")},
            {"manifest": self.manifest[:-1]},
        ):
            with self.subTest(changed=changed), self.assertRaises(SupplySupervisorError):
                _arguments({**self.handoff["operation"], **changed}, SESSION)

    def test_no_dispatch_if_original_pet_or_resume_point_changed(self):
        for changed in (
            {"instance": 18},
            {"instance": "20"},
            {"manifest": ""},
            {"pet_id": 5000041},
            {"character_id": 9},
            {"resume_only": False},
            {"phase": "pet_set"},
        ):
            with self.subTest(changed=changed), patch.dict(self.handoff["resume"]["startup"], changed):
                self.wake.write_text(SESSION + "\n")
                self.assertTrue(poll(self.supervisor))
                self.assertFalse(self.actions or self.resumes)

    def test_partial_returns_progress_in_new_scene_even_if_buy_authorization_revoked(self):
        self.management.write_text("manage_pet=1\nmanage_pet_buy=1\nmanage_cash=0\n")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [self.args])
        (payload,) = self.resumes
        self.assertEqual(payload["operation"], self.handoff["operation"])
        self.assertEqual(payload["resume"], self.handoff["resume"])
        self.assertEqual(payload["result"], {**self.response["data"], "ok": True, "map_id": 100, "scene_generation": 9})
        self.assertEqual(self.fence()["step"], "agent:partial")

    def test_no_buy_is_not_upgraded_when_management_allows_it(self):
        self.handoff["operation"]["buy"] = 0
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [self.args])
        self.assertTrue(self.resumes[0]["result"]["ok"])

    def test_disabled_pet_never_enters_shop(self):
        self.management.write_text("manage_pet=0\nmanage_pet_buy=1\nmanage_cash=1\n")
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)
        self.assertEqual(self.resumes[0]["result"]["status"], "rejected")

    def test_paid_and_withdrawn_progress_is_not_replayed_on_duplicate_wake(self):
        self.response["data"].update(status="filled", purchased=2, spent=810)
        del self.response["data"]["cause"]
        self.assertTrue(poll(self.supervisor))
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [[*self.args, "--buy"]])
        (payload,) = self.resumes
        self.assertEqual(payload["result"]["spent"], 810)
        self.assertEqual(payload["result"]["status"], "filled")

    def test_rejection_after_shop_exit_can_resume(self):
        self.response = {"ok": False, "error": {"code": "pet_purchase_rejected", "details": {"cause": "page_changed"}}}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["cause"], "page_changed")
        self.assertEqual(self.resumes[0]["result"]["status"], "rejected")

    def test_already_owned_returns_success_without_a_scene_change(self):
        self.after = {}
        self.response["data"].update(status="filled", withdrawn=0)
        del self.response["data"]["cause"]
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(
            self.resumes[0]["result"], {**self.response["data"], "ok": True, "map_id": 100, "scene_generation": 6}
        )

    def test_partial_confirms_without_scene_change(self):
        self.after = {}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["status"], "partial")
        self.assertEqual(self.fence()["status"], "completed")

    def test_wrong_pet_counts_or_spending_cannot_confirm_receipt(self):
        for changed in (
            {"character_id": 8},
            {"instance": 17},
            {"pet_id": 5000041},
            {"withdrawn": True},
            {"purchased": 1},
            {"spent": 1},
            {"purchased": 8, "spent": 400},
            {"status": "delivered_set"},
        ):
            with self.subTest(changed=changed), self.assertRaises(SupplySupervisorError):
                _receipt({"ok": True, "data": {**self.response["data"], **changed}}, self.handoff, self.request)

    def test_purchase_after_downgrade_is_not_confirmed(self):
        self.management.write_text("manage_pet=1\nmanage_cash=1\n")
        self.response["data"].update(purchased=1, spent=200)
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [self.args])
        self.assertFalse(self.resumes)
        self.assertEqual(self.fence()["status"], "unknown")

    def test_unknown_waits_for_shop_exit_then_only_resumes_idle(self):
        self.response = {"ok": False, "error": {"code": "pet_purchase_unconfirmed"}}
        self.assertTrue(self.supervisor.poll_once())
        page = {"grid_count": 0, "notice_count": 1, "modal_count": 0}
        with patch("beidou_pilot.cashshop.read_cashshop", return_value=page):
            self.assertFalse(self.supervisor.poll_once())
            self.assertTrue(self.supervisor.control_lease_path.exists())
            page["notice_count"] = 0
            self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertFalse(self.resumes or self.supervisor.control_lease_path.exists())
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertEqual(len(self.actions), 1)
