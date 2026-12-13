"""离线验证探索说明页只结束一次；保留真实对话读取、按钮选择及两次派发核对。"""

from contextlib import redirect_stdout
from copy import deepcopy
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot import dialogs
from beidou_pilot.backend import Backend
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.cli import main
from beidou_pilot.control_lease import CHARACTER_ENV, TOKEN_ENV
from beidou_pilot.errors import ClientError
from .test_bridge import BridgeFiles


class AgentNoticeTest(unittest.TestCase):
    def setUp(self):
        folder = self.enterContext(tempfile.TemporaryDirectory())
        files = BridgeFiles(Path(folder))
        self.enterContext(patch.dict(os.environ, files.environment, BEIDOU_WORKBENCH_ENV="dev"))
        os.environ.update({TOKEN_ENV: "fixture", CHARACTER_ENV: "4"})
        self.backend = Backend(files.root)
        self.state = files.state
        self.lease = {
            "token": "fixture",
            "sender": "agent-operation",
            "owner": "supply",
            "run_id": self.state["run_id"],
            "instance_id": self.state["instance_id"],
        }
        self.backend.paths.control_lease.write_text(json.dumps(self.lease))
        view = {
            "instance_id": self.state["instance_id"],
            "client": {"run_id": self.state["run_id"]},
            "scene_generation": 1,
            "unavailable": [],
        }
        self.shop = dict(view, open=False, quantity_dialog=None)
        self.end = {
            "control_id": 2,
            "click_validation": "verified-observed-case",
            "root_rect": {"left": 708, "top": 556, "right": 793, "bottom": 575},
        }
        self.page = {
            **view,
            "dialog_open": True,
            "script_dialog_open": False,
            "focused_talk_dialog_open": True,
            "registered_talk_dialog_open": True,
            "registered_talk_count": 1,
            "dialog_address": "0x1234",
            "focused_window": {"address": "0x1234", "type_name": "CUITalk"},
            "npc_id": 9000066,
            "dialog_type": 0,
            "lines": ["你需要前往相应的地图收集进度，去寻找踪迹吧！"],
            "choices": [],
            "buttons": [
                {"control_id": 1, "root_rect": {"left": 1174, "top": 556, "right": 1220, "bottom": 574}},
                self.end,
            ],
        }
        self.closed = {
            **view,
            "dialog_open": None,
            "script_dialog_open": False,
            "focused_talk_dialog_open": False,
            "registered_talk_dialog_open": False,
            "registered_talk_count": 0,
            "npc_id": None,
            "dialog_address": None,
            "dialog_type": None,
            "buttons": [],
            "choices": [],
            "lines": [],
        }
        self.pages = []
        self.enterContext(patch.object(BridgeClient, "snapshot", side_effect=lambda: deepcopy(self.state)))
        self.enterContext(patch.object(Backend, "read", side_effect=self.read))
        self.enterContext(patch.object(dialogs.time, "sleep"))
        self.click = self.enterContext(patch.object(dialogs.win32_input, "click_root"))

    def read(self, name):
        if name == "dialog":
            if self.pages:
                return self.pages.pop(0)
            return self.closed if self.click.called else self.page
        if name == "stage":
            return {"game_geometry": {"x": 323, "y": 119, "width": 1280, "height": 720}}
        if name == "shop":
            return self.shop
        if name == "observe":
            return {}
        raise AssertionError(name)

    def cli(self, *args):
        output = io.StringIO()
        with redirect_stdout(output):
            main(["--json", "--root", str(self.backend.root), "dialog", "dismiss-notice", *args])
        return json.loads(output.getvalue())

    def rejected(self):
        with self.assertRaises(ClientError) as raised:
            dialogs.dismiss_notice(self.backend, 9000066)
        self.assertEqual(raised.exception.code, "agent_notice_rejected")
        self.click.assert_not_called()

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_live_cli_ends_only_the_verified_notice_then_observes_without_replay(self):
        # 初读时窗口仍在滑动；实际选中与即将派发的两次布局须完全一致。
        first = deepcopy(self.page)
        first["buttons"][1]["root_rect"] = None
        self.pages = [first, self.page, self.page, self.page, self.closed]
        report = self.cli("--npc-id", "9000066")
        self.assertEqual(report["data"], {"npc_id": 9000066, "character_id": 4, "status": "dismissed"})
        self.assertEqual(self.cli("--npc-id", "9000066")["data"]["status"], "already_closed")
        self.click.assert_called_once()
        self.assertEqual(self.click.call_args.args[1:], (750, 565))

    def test_invalid_target_or_unrelated_options_never_dispatch(self):
        for args in ([], ["--npc-id", "9010000"], ["--npc-id", "9000066", "--accept"], ["next", "--npc-id", "9000066"]):
            with self.subTest(args=args):
                self.assertEqual(self.cli(*args)["error"]["code"], "agent_notice_rejected")
        self.click.assert_not_called()

    def test_requires_current_agent_lease_and_released_input(self):
        for target, change in (
            (os.environ, {"BEIDOU_WORKBENCH_ENV": "unknown"}),
            (os.environ, {CHARACTER_ENV: "5"}),
            (os.environ, {TOKEN_ENV: "other"}),
            (os.environ, {dialogs.INTERACTION_ENV: "quest"}),
            (self.state, {"held_keys": [38]}),
            (self.state, {"scripts": [{"status": "completed", "control_released": False}]}),
            (self.state, {"character": {"id": 6}}),
            (self.shop, {"open": True}),
            (self.shop, {"quantity_dialog": {}}),
            (self.shop, {"unavailable": ["unknown"]}),
        ):
            with self.subTest(change=change), patch.dict(target, change):
                self.rejected()
        for change in ({"owner": "quest"}, {"sender": "cli"}, {"run_id": "old"}, {"instance_id": "other"}):
            with self.subTest(change=change):
                self.backend.paths.control_lease.write_text(json.dumps({**self.lease, **change}))
                self.rejected()
        self.backend.paths.control_lease.unlink()
        self.rejected()

    def test_unrelated_or_ambiguous_dialog_stops_before_input(self):
        for change in (
            {"script_dialog_open": True},
            {"focused_talk_dialog_open": False},
            {"registered_talk_dialog_open": False},
            {"registered_talk_count": 2},
            {"dialog_type": 1},
            {"npc_id": 9010000},
            {"choices": [{"link_id": 1}]},
            {"lines": ["  "]},
            {"buttons": [self.end]},
            {"buttons": [self.end, self.end]},
            {"buttons": [*self.page["buttons"], {"control_id": 8193}]},
            {"buttons": [{"control_id": 1}, dict(self.end, click_validation="not-covered")]},
            {"buttons": [{"control_id": 1}, dict(self.end, root_rect=None)]},
            {"focused_window": {"address": "0x4567", "type_name": "CUITalk"}},
        ):
            with self.subTest(change=change), patch.dict(self.page, change):
                self.rejected()

    def test_final_read_must_match_page_identity_and_actual_button(self):
        moved = dict(self.end, root_rect=dict(self.end["root_rect"], left=710))
        for change in (
            {"buttons": [{"control_id": 1}, moved]},
            {"lines": ["另一页"]},
            {"dialog_address": "0xbeef"},
            {"scene_generation": 2},
            {"client": {"run_id": "other"}},
            {"instance_id": "other"},
        ):
            with self.subTest(change=change):
                self.pages = [self.page, self.page, {**self.page, **change}]
                self.rejected()

    def test_notice_closed_before_click_does_not_consume_input(self):
        self.pages = [self.page, self.page, self.closed, self.closed]
        self.assertEqual(dialogs.dismiss_notice(self.backend, 9000066)["status"], "already_closed")
        self.click.assert_not_called()

    def test_ambiguous_close_or_scene_change_after_input_never_retries(self):
        for target, change in (
            (self.closed, {"registered_talk_count": 1}),
            (self.state, {"scene_generation": 2}),
            (self.state, {"character": {"id": 9}}),
            (self.shop, {"open": True}),
        ):
            with self.subTest(change=change), patch.dict(target):
                self.click.reset_mock()
                self.click.side_effect = lambda *_: target.update(change)
                with self.assertRaises(ClientError) as raised:
                    dialogs.dismiss_notice(self.backend, 9000066)
                self.assertEqual(raised.exception.code, "agent_notice_unconfirmed")
                self.click.assert_called_once()

    def test_lost_click_receipt_is_not_a_rejection(self):
        self.click.side_effect = ClientError("win32_input_not_confirmed", "unknown")
        with self.assertRaises(ClientError) as raised:
            dialogs.dismiss_notice(self.backend, 9000066)
        self.assertEqual(raised.exception.code, "agent_notice_unconfirmed")
        self.click.assert_called_once()

    def test_no_replay_when_window_does_not_close(self):
        self.pages = [self.page] * 4
        with patch.object(dialogs.time, "monotonic", side_effect=[0, 2]), self.assertRaises(ClientError) as raised:
            dialogs.dismiss_notice(self.backend, 9000066)
        self.assertEqual(raised.exception.code, "agent_notice_unconfirmed")
        self.click.assert_called_once()
