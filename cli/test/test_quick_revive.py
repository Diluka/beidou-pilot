from contextlib import nullcontext
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

from beidou_pilot.errors import ClientError
from beidou_pilot.quick_revive import quick_revive


class QuickReviveTests(unittest.TestCase):
    def test_active_bot_receipt_confirms_without_restarting_bot(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            role = Path(directory)
            backend = MagicMock(root=role / "runtime/default/current-run")
            queue = role / "bot/queue"
            (queue / "done").mkdir(parents=True)
            state = {"scripts": [{"id": "session-1", "status": "running", "modules": [{"name": "lib.idle"}]}]}

            def publish(root, kind, request_id, _created, session_id, character_id):
                self.assertEqual((root, kind, session_id, character_id), (queue, "revive", "session-1", 22))
                (queue / "done" / request_id).write_text("ok\n", encoding="utf-8")

            with (
                patch.dict("os.environ", {"BEIDOU_BOT_ROOT": str(role / "bot")}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_revive.quick_observe", return_value=(state, {"id": 22, "hp": 0})),
                patch("beidou_pilot.quick_revive.publish_quick_command", side_effect=publish),
                patch("beidou_pilot.quick_revive.revive") as fallback,
            ):
                self.assertEqual(quick_revive(backend, "instance-1", 22)["status"], "revived")
                root = r"Z:\opt\beidou-pilot\bot"
                state["scripts"] = [
                    {
                        "id": "session-1",
                        "status": "running",
                        "module_root": root,
                        "modules": [{"name": "lib.agent.manager"}, {"name": "lib.agent.scheduler"}],
                    },
                    {
                        "id": "worker",
                        "status": "running",
                        "module_root": root,
                        "modules": [{"name": "lib.combat.executor"}],
                    },
                ]
                self.assertEqual(quick_revive(backend, "instance-1", 22)["status"], "revived")
                state["scripts"].pop(0)
                with self.assertRaises(ClientError) as busy:
                    quick_revive(backend, "instance-1", 22)
                self.assertEqual(busy.exception.code, "input_busy")
                fallback.assert_not_called()

    def test_survival_only_uses_native_revive_without_cancelling_it(self) -> None:
        backend = MagicMock(root=Path("not-used"))
        guard = {
            "id": "guard",
            "status": "running",
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.survival"}],
        }
        state = {"run_id": "dev-run", "scripts": [guard]}
        with (
            patch("beidou_pilot.cli.control", return_value=nullcontext()),
            patch("beidou_pilot.quick_revive.bot_mailbox"),
            patch("beidou_pilot.quick_revive.quick_observe", return_value=(state, {"id": 22, "hp": 0})),
            patch("beidou_pilot.quick_revive.publish_quick_command") as publish,
            patch("beidou_pilot.quick_revive.revive", return_value={"status": "revived"}) as fallback,
        ):
            self.assertEqual("revived", quick_revive(backend, "instance-1", 22)["status"])
        fallback.assert_called_once_with(backend, expected_run=("instance-1", "dev-run"))
        publish.assert_not_called()

    def test_unknown_health_never_dispatches(self) -> None:
        backend = MagicMock(root=Path("not-used"))
        with (
            patch("beidou_pilot.cli.control", return_value=nullcontext()),
            patch("beidou_pilot.quick_revive.quick_observe", return_value=({}, {"id": 22})),
            patch("beidou_pilot.quick_revive.publish_quick_command") as publish,
            patch("beidou_pilot.quick_revive.revive") as fallback,
        ):
            with self.assertRaises(ClientError) as error:
                quick_revive(backend, "instance-1", 22)
            self.assertEqual(error.exception.code, "character_unavailable")
            publish.assert_not_called()
            fallback.assert_not_called()
