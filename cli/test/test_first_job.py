"""冒险家一转任务入口的离线合同。"""

from contextlib import nullcontext, redirect_stdout
import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from beidou_pilot import first_job
from beidou_pilot.cli import main, parser
from beidou_pilot.errors import ClientError


class FirstJobRequestTest(unittest.TestCase):
    def test_cli_exposes_submit_wait_and_result_forms(self) -> None:
        start = parser().parse_args(["advancement", "start", "magician"])
        self.assertEqual(("start", "magician"), (start.action, start.direction))
        wait = parser().parse_args(["advancement", "wait", "req-1", "--slot", "3", "--seconds", "0"])
        self.assertEqual(("wait", "req-1", 3, 0.0), (wait.action, wait.request_id, wait.slot, wait.seconds))
        result = parser().parse_args(["advancement", "result", "req-1", "--slot", "3"])
        self.assertEqual(("result", "req-1", 3), (result.action, result.request_id, result.slot))

    def test_wait_rejects_non_finite_timeout(self) -> None:
        with tempfile.TemporaryDirectory() as temporary, self.assertRaisesRegex(ClientError, "0 到 900"):
            first_job.wait(Path(temporary), "req-1", 1, float("nan"), "run-1")

    def test_start_does_not_hold_the_short_input_lock(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            output = io.StringIO()
            pending = {"status": "pending", "request_id": "req-1", "slot": 1, "direction": "magician"}
            with (
                patch(
                    "beidou_pilot.cli.Backend",
                    return_value=SimpleNamespace(root=Path(temporary), name="beidou", instance="default"),
                ),
                patch("beidou_pilot.cli.control", side_effect=AssertionError("unexpected input lock")) as control,
                patch("beidou_pilot.first_job.start", return_value=pending) as start,
                patch.dict("os.environ", {"RUN_ID": "run-1"}),
                redirect_stdout(output),
            ):
                code = main(
                    [
                        "--root",
                        temporary,
                        "--json",
                        "advancement",
                        "start",
                        "magician",
                    ]
                )
            self.assertEqual(0, code)
            self.assertEqual(pending, json.loads(output.getvalue())["data"])
            start.assert_called_once_with(Path(temporary), "magician", "run-1")
            control.assert_not_called()

    def test_batch_rejects_advancement_commands_before_submission(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            batch = root / "batch.json"
            batch.write_text(json.dumps([["advancement", "wait", "req-1", "--slot", "1"]]), encoding="utf-8")
            output = io.StringIO()
            with (
                patch(
                    "beidou_pilot.cli.Backend",
                    return_value=SimpleNamespace(root=root, name="beidou", instance="default"),
                ),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.first_job.wait") as wait,
                redirect_stdout(output),
            ):
                code = main(["--root", temporary, "--json", "batch", "--file", str(batch)])
            self.assertEqual(2, code)
            self.assertEqual("usage", json.loads(output.getvalue())["error"]["code"])
            wait.assert_not_called()

    def test_five_directions_have_exact_first_jobs(self) -> None:
        self.assertEqual(
            {
                "warrior": (100, 10, 102000003, 1022000),
                "magician": (200, 8, 101000003, 1032001),
                "bowman": (300, 10, 100000201, 1012100),
                "thief": (400, 10, 103000003, 1052001),
                "pirate": (500, 10, 120000101, 1090000),
            },
            {
                direction: (plan.target_job, plan.min_level, plan.map_id, plan.npc_id)
                for direction, plan in first_job.PLANS.items()
            },
        )

    def test_start_publishes_distinct_request_without_claiming_completion(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            pending = first_job.start(root, "magician", "run-1")
            self.assertEqual("pending", pending["status"])
            self.assertEqual(1, pending["slot"])
            self.assertEqual("magician", pending["direction"])
            request = (root / "bot/advancement/slot1.request").read_text(encoding="utf-8")
            self.assertIn("selector=first-job:magician\n", request)
            self.assertIn("run_id=run-1\n", request)
            self.assertIn(f"sender=first-job:{pending['request_id']}\n", request)

    def test_configured_quest_root_selects_the_supervisor_mailbox(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            quest_root = root / "stable/bot/quest"
            with patch.dict("os.environ", {"BEIDOU_QUEST_ROOT": str(quest_root)}):
                pending = first_job.start(root / "runtime/run-1", "warrior", "run-1")
                request = quest_root.parent / f"advancement/slot{pending['slot']}.request"
                self.assertTrue(request.is_file())
                reply = request.with_suffix(".reply")
                request.unlink()
                reply.write_text(
                    "run_id=run-1\n"
                    "created_ms=123\n"
                    f"sender=first-job:{pending['request_id']}\n"
                    "outcome=succeeded\n"
                    "message=冒险家一转完成：warrior，job=100。\n",
                    encoding="utf-8",
                )
                result = first_job.result(root / "runtime/run-1", pending["request_id"], pending["slot"], "run-1")
            self.assertEqual("succeeded", result["status"])
            self.assertFalse(reply.exists())

    def test_wait_returns_structured_outcome_and_removes_consumed_reply(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            reply = root / "bot/advancement/slot3.reply"
            reply.parent.mkdir(parents=True)
            reply.write_text(
                "run_id=run-1\n"
                "created_ms=123\n"
                "sender=first-job:req-1\n"
                "outcome=succeeded\n"
                "message=冒险家一转完成：warrior，job=100。\n",
                encoding="utf-8",
            )
            result = first_job.wait(root, "req-1", 3, 0, "run-1")
            self.assertEqual(
                {
                    "status": "succeeded",
                    "request_id": "req-1",
                    "message": "冒险家一转完成：warrior，job=100。",
                    "created_ms": 123,
                    "slot": 3,
                },
                result,
            )
            self.assertFalse(reply.exists())


if __name__ == "__main__":
    unittest.main()
