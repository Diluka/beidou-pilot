"""以工作台命令参数和原生桥快照验证队伍管理。"""

import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.backend import ClientError
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.cli import dispatch, parser

GENERATIONS = ["--scene-generation", "9", "--party-generation", "4"]
NONE = {"status": "none", "generation": 4}
LEADER = {"status": "joined", "generation": 4, "id": 81, "leader_id": 7, "member_ids": [7, 8, 10]}
MEMBER = dict(LEADER, leader_id=8)
TARGET = {"character_id": 9, "name": "同图玩家", "level": 23}


class QuickPartyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.request = Path(tmp.name) / "runtime/bridge/party-action.txt"
        self.backend = SimpleNamespace(
            root=Path(tmp.name),
            name="beidou",
            instance="default",
            runtime=SimpleNamespace(character_id=7, run_id="run"),
            paths=SimpleNamespace(bridge=self.request.parent),
        )
        self.request.parent.mkdir(parents=True)
        (self.backend.root / "bot").mkdir()
        (self.backend.root / "bot/management.state").write_text("manage_party=1\n")
        self.parser = parser()
        self.state = {
            "instance_id": "instance",
            "run_id": "run",
            "pid": 123,
            "ready": True,
            "map_id": 100,
            "scene_generation": 9,
            "character": {"id": 7, "name": "本人", "level": 25, "party": LEADER},
            "players": [{"character_id": 8, "name": "队友", "level": None}, TARGET],
            "players_complete": True,
        }
        self.clock = self.enterContext(patch("beidou_pilot.quick_party.time"))
        self.clock.time.return_value = 123
        self.clock.monotonic.side_effect = [0, 0, 0.1, 0.2, 5]
        self.snapshot = self.enterContext(patch.object(BridgeClient, "snapshot", return_value=self.state))

    def command(self, action, target=9):
        args = ["quick", "party", action]
        if action != "list":
            args.extend(GENERATIONS)
        if action == "invite":
            args.extend(["--target-id", str(target)])
        return dispatch(self.backend, self.parser.parse_args(args))

    def reply(self, status="dispatched", **changes):
        def snapshot():
            if not self.request.exists():
                return self.state
            request_id, _, action, _ = self.request.read_text(encoding="ascii").split()[6:]
            result = dict(
                self.state,
                party_action={"request_id": request_id, "action": action, "status": status, "reason": "test"},
            )
            result.update(changes)
            return result

        self.snapshot.side_effect = snapshot

    def test_disabled_party_allows_observation_without_publishing(self):
        root = self.backend.root / "role/bot"
        root.mkdir(parents=True)
        with patch.dict("os.environ", {"BEIDOU_BOT_ROOT": str(root)}):
            (root / "management.state").write_text("manage_party=1\nmanage_party=0\n", encoding="utf-8")
            self.assertEqual(self.command("list")["role"], "leader")
            for action, party in (("invite", NONE), ("leave", MEMBER), ("disband", LEADER)):
                self.state["character"]["party"] = party
                with self.subTest(action=action), self.assertRaises(ClientError) as error:
                    self.command(action)
                self.assertEqual(error.exception.code, "management_disabled")
                self.assertFalse(self.request.exists())
            (root / "management.state").write_text("manage_party=0\nmanage_party=1\n", encoding="utf-8")
            self.reply()
            self.assertEqual(self.command("invite")["status"], "dispatched")

    def test_required_parameters(self):
        for action in ("invite", "leave", "disband"):
            params = [*GENERATIONS]
            if action == "invite":
                params.extend(["--target-id", "9"])
            for i in range(0, len(params), 2):
                with self.subTest(action=action, missing=params[i]), self.assertRaises(ClientError):
                    self.parser.parse_args(["quick", "party", action, *params[:i], *params[i + 2 :]])
        for target in (0, -1, "1.5", "9 8"):
            with self.assertRaises(ClientError) as error:
                self.command("invite", target)
            self.assertEqual(error.exception.code, "usage")
        self.snapshot.assert_not_called()

    def test_list_separates_actual_roster_and_same_map_candidates(self):
        self.state["players"].extend(
            [
                dict(TARGET, character_id=7),
                dict(TARGET, character_id=None),
                dict(TARGET, character_id=True),
                dict(TARGET, character_id=12, name=" "),
                dict(TARGET, character_id=13, name=None),
            ]
        )
        self.assertEqual(
            self.command("list"),
            {
                "instance_id": "instance",
                "character_id": 7,
                "map_id": 100,
                "scene_generation": 9,
                "party_generation": 4,
                "role": "leader",
                "party_id": 81,
                "leader_id": 7,
                "members": [
                    {"id": 7, "name": "本人", "level": 25},
                    {"id": 8, "name": "队友", "level": None},
                    {"id": 10, "name": None, "level": None},
                ],
                "players": [{"id": 9, "name": "同图玩家", "level": 23}],
                "players_complete": True,
            },
        )
        self.assertFalse(self.request.exists())

    def test_old_bridge_and_unconfirmed_rosters_are_not_solo(self):
        del self.state["character"]["party"]
        with self.assertRaises(ClientError) as error:
            self.command("list")
        self.assertEqual(error.exception.code, "unsupported_capability")
        for party in (
            {"status": "unknown"},
            dict(NONE, generation=0),
            dict(LEADER, leader_id=None),
            dict(LEADER, leader_id=11),
            dict(LEADER, member_ids=[7, 8, 7]),
            dict(MEMBER, member_ids=[8]),
        ):
            self.state["character"]["party"] = party
            self.assertEqual(self.command("list")["role"], "unknown")
            for action in ("invite", "leave", "disband"):
                with self.assertRaises(ClientError):
                    self.command(action)
        self.assertFalse(self.request.exists())

    def test_invite_while_hunting_is_dispatched_not_joined(self):
        self.state["scripts"] = [{"id": "hunt", "status": "running"}]
        self.reply()
        result = self.command("invite")
        self.assertEqual(result["status"], "dispatched")
        self.assertIn("以队伍成员为准", result["message"])
        self.assertRegex(self.request.read_bytes(), rb"^1 instance run 7 9 4 [a-f0-9]{32} 126000 invite 9\n\Z")

    def test_invite_without_bot_or_existing_party(self):
        self.state["character"]["party"] = NONE
        self.state["map_id"] = 0
        self.reply()
        self.assertEqual(self.command("invite")["status"], "dispatched")

    def test_role_and_target_checked_before_publishing(self):
        for party, action, target in (
            (NONE, "leave", 0),
            (NONE, "disband", 0),
            (MEMBER, "invite", 9),
            (MEMBER, "disband", 0),
            (LEADER, "leave", 0),
            (LEADER, "invite", 7),
            (LEADER, "invite", 8),
            (LEADER, "invite", 111),
            (dict(LEADER, member_ids=[7, 8, 10, 11, 12, 13]), "invite", 9),
            (dict(LEADER, generation=5), "disband", 0),
        ):
            self.state["character"]["party"] = party
            with self.subTest(party=party, action=action, target=target), self.assertRaises(ClientError):
                self.command(action, target)
        self.assertFalse(self.request.exists())

    def test_incomplete_or_ambiguous_players_block_invitation(self):
        for players, complete in (
            ([TARGET], False),
            (None, None),
            ([TARGET, TARGET], True),
            ([dict(TARGET, name="")], True),
        ):
            self.state.update(players=players, players_complete=complete)
            with self.assertRaises(ClientError):
                self.command("invite")
        self.assertFalse(self.request.exists())

    def test_stale_identity_or_scene_blocks_request(self):
        before = self.state
        for changes in ({"instance_id": ""}, {"character": {"id": 3}}, {"scene_generation": 10}, {"ready": False}):
            self.snapshot.return_value = dict(before, **changes)
            with self.assertRaises(ClientError):
                self.command("invite")
        self.assertFalse(self.request.exists())

    def test_pending_action_not_replaced(self):
        self.request.write_text("pending")
        with self.assertRaises(ClientError) as error:
            self.command("invite")
        self.assertEqual(error.exception.code, "party_busy")
        self.assertEqual(self.request.read_text(), "pending")
        self.assertEqual(list(self.request.parent.iterdir()), [self.request])

    def test_leave_waits_for_actual_departure(self):
        self.state["character"]["party"] = MEMBER
        self.state.update(players=None, players_complete=False)
        self.reply()

        def leave(_):
            self.state["character"]["party"] = dict(NONE, generation=5, departure="leave")

        self.clock.sleep.side_effect = leave
        self.assertEqual(self.command("leave")["status"], "completed")
        self.assertEqual(self.snapshot.call_count, 3)
        self.assertTrue(self.request.read_bytes().endswith(b" leave 0\n"))

    def test_leader_disband(self):
        self.reply(character={"id": 7, "party": dict(NONE, generation=5, departure="disband")})
        self.assertEqual(self.command("disband")["status"], "completed")
        self.assertTrue(self.request.read_bytes().endswith(b" disband 0\n"))

    def test_leaving_is_not_confirmed_disband(self):
        self.reply(character={"id": 7, "party": dict(NONE, generation=5, departure="leave")})
        with self.assertRaises(ClientError) as error:
            self.command("disband")
        self.assertEqual(error.exception.code, "party_changed")

    def test_dispatched_without_departure_times_out(self):
        self.reply()
        with self.assertRaises(ClientError) as error:
            self.command("disband")
        self.assertEqual(error.exception.code, "party_unknown")

    def test_mismatched_receipt_does_not_confirm_or_replay(self):
        self.reply(party_action={"request_id": "other", "action": "invite", "status": "dispatched"})
        with self.assertRaises(ClientError) as error:
            self.command("invite")
        self.assertEqual(error.exception.code, "party_unknown")
        self.assertEqual(self.request.read_text().split()[6], error.exception.details["request_id"])

    def test_reply_requires_same_run(self):
        self.reply(run_id="another")
        with self.assertRaises(ClientError) as error:
            self.command("invite")
        self.assertEqual(error.exception.code, "bridge_identity_changed")

    def test_reply_requires_original_process_even_in_same_run(self):
        self.reply(instance_id="another")
        with self.assertRaises(ClientError) as error:
            self.command("invite")
        self.assertEqual(error.exception.code, "bridge_identity_changed")

    def test_reply_requires_same_character(self):
        self.reply(character={"id": 11, "party": dict(NONE, generation=5)})
        with self.assertRaises(ClientError) as error:
            self.command("disband")
        self.assertEqual(error.exception.code, "character_changed")

    def test_unknown_receipt_is_not_a_success_even_if_no_longer_in_party(self):
        self.reply("unknown", character={"id": 7, "party": dict(NONE, generation=5)})
        with self.assertRaises(ClientError) as error:
            self.command("disband")
        self.assertEqual(error.exception.code, "party_unknown")

    def test_native_rejection(self):
        self.reply("rejected")
        with self.assertRaises(ClientError) as error:
            self.command("invite")
        self.assertEqual(error.exception.code, "party_rejected")
        self.assertEqual(error.exception.details["reason"], "test")
