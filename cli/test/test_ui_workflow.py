"""验证流程调度本身和实际按键原语的契约。"""

from unittest import TestCase
from unittest.mock import Mock, patch

from beidou_pilot import win32_input
from beidou_pilot.errors import ClientError
from beidou_pilot.ui_workflow import Operation, Outcome, Workflow


class WorkflowTests(TestCase):
    def test_observation_only_never_calls_input(self):
        flow = Workflow({}, self.fail)
        read = Mock(side_effect=[False, True])
        self.assertTrue(flow.wait_for("arrive", read, bool, wait=1, interval=0, failure=("timeout", "未到达")))
        self.assertEqual(read.call_count, 2)
        with self.assertRaises(ClientError) as failure:
            flow.wait_for("closed", lambda: False, bool, wait=0, failure=("window_blocked", "关闭未确认"))
        self.assertEqual(
            failure.exception.details["workflow"], {"step": "closed", "attempts": 0, "reason": "window_blocked"}
        )

    def test_initial_does_not_inherit_input_count_or_submit_again(self):
        flow = Workflow({}, self.fail)
        node = Operation("activate", self.fail, bool, self.fail, ("missing", "窗口不可用"))
        self.assertEqual(flow.ensure(node, initial=Outcome(True, 2)), Outcome(True, 0))

    def test_guard_failure_is_zero_attempts_and_cleanup_does_not_replace_it(self):
        log = {}
        flow = Workflow(log, Mock(side_effect=ClientError("disabled", "授权已撤销")))
        with self.assertRaises(ClientError):
            flow.once("pay", self.fail)
        with self.assertRaises(ClientError):
            flow.once("close", self.fail)
        self.assertEqual(log["workflow"], {"step": "pay", "attempts": 0, "reason": "disabled"})

    def test_page_down_lost_press_still_sends_release_and_observes(self):
        backend = Mock()
        with patch.object(win32_input, "BridgeClient") as bridge:
            send = bridge.return_value.win32_input
            send.side_effect = [ClientError("win32_input_not_confirmed", "丢回执"), {}]
            page = Operation(
                "page",
                Mock(side_effect=[1, 2]),
                lambda n: n == 2,
                lambda _: win32_input.cashshop_key(backend, 34),
                ("page_missing", "没有翻页"),
            )
            self.assertEqual(Workflow({}, lambda: None).ensure(page), Outcome(2, 1))
            self.assertEqual(
                [(c.kwargs["down"], c.kwargs["cash_shop"]) for c in send.call_args_list], [(1, True), (0, True)]
            )

    def test_release_unknown_cannot_proceed_based_only_on_page_number(self):
        with patch.object(win32_input, "BridgeClient") as bridge:
            send = bridge.return_value.win32_input
            send.side_effect = [{}, ClientError("win32_input_not_confirmed", "丢回执")]
            page = Operation(
                "page",
                Mock(side_effect=[1, 2]),
                lambda n: n == 2,
                lambda _: win32_input.cashshop_key(Mock(), 34),
                ("page_missing", "没有翻页"),
            )
            with self.assertRaises(ClientError) as caught:
                Workflow({}, lambda: None).ensure(page, attempts=2)
            self.assertEqual(caught.exception.code, "win32_key_release_unconfirmed")
            self.assertEqual(send.call_count, 2)
