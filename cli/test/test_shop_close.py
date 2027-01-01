"""商店关闭只提交一次原生请求，并以后验窗口链确认结果。"""

import unittest
from unittest.mock import Mock, patch

from beidou_pilot.errors import ClientError
from beidou_pilot.shop import close_shop


class ShopCloseTest(unittest.TestCase):
    @staticmethod
    def opened(window=None, *, quantity_dialog=None):
        return {
            "open": True,
            "window": window or {
                "address": "0x1",
                "instance_ref": "0x1:0x2:0x3",
                "vtables": ["0xafe110"],
            },
            "npc_id": 1011000,
            "quantity_dialog": quantity_dialog,
            "unavailable": [],
        }

    @staticmethod
    def closed():
        return {"open": False, "window": None, "npc_id": None, "quantity_dialog": None, "unavailable": []}

    def test_shop_closed_but_window_remains_is_not_success(self):
        backend = Mock()
        backend.read.side_effect = lambda domain: (
            self.closed()
            if domain == "shop"
            else {"windows": [{"vtables": ["0xafe110"]}], "unavailable": []}
        )
        with patch("beidou_pilot.shop._native_lifecycle_request") as request, self.assertRaises(ClientError) as raised:
            close_shop(backend)
        self.assertEqual("shop_close_not_confirmed", raised.exception.code)
        self.assertIsNone(raised.exception.details["input_recovered"])
        request.assert_not_called()

    def test_unavailable_window_observation_does_not_prove_closed(self):
        backend = Mock()
        backend.read.side_effect = lambda domain: (
            self.closed() if domain == "shop" else {"windows": [], "unavailable": ["window_chain"]}
        )
        with patch("beidou_pilot.shop._native_lifecycle_request") as request, self.assertRaises(ClientError) as raised:
            close_shop(backend)
        self.assertEqual("shop_close_not_confirmed", raised.exception.code)
        request.assert_not_called()

    def test_quantity_dialog_rejects_without_native_request(self):
        backend = Mock()
        backend.read.return_value = self.opened(quantity_dialog={"count": 1})
        with patch("beidou_pilot.shop._native_lifecycle_request") as request, self.assertRaises(ClientError) as raised:
            close_shop(backend)
        self.assertEqual("shop_quantity_dialog_open", raised.exception.code)
        request.assert_not_called()

    def test_one_native_request_confirms_closed_window_chain(self):
        backend = Mock()
        shop_states = [self.opened(), self.closed()]
        backend.read.side_effect = lambda domain: (
            shop_states.pop(0)
            if domain == "shop"
            else {"windows": [{"vtables": ["0xb3f13c"]}], "unavailable": []}
        )
        identity = {"request_id": "a" * 32}
        with (
            patch("beidou_pilot.shop._native_lifecycle_request", return_value=identity) as request,
            patch("beidou_pilot.shop._lifecycle_identity_unchanged", return_value=True),
        ):
            result = close_shop(backend)
        self.assertEqual(
            {
                "closed": True,
                "already_closed": False,
                "changed": True,
                "quantity_cancelled": False,
                **identity,
            },
            result,
        )
        request.assert_called_once_with(
            backend,
            "close",
            window=1,
            window_token_a=2,
            window_token_b=3,
            shop_npc=1011000,
        )

    def test_identity_change_after_native_call_is_unknown_without_retry(self):
        changed = self.opened({
            "address": "0x4",
            "instance_ref": "0x4:0x5:0x6",
            "vtables": ["0xafe110"],
        })
        backend = Mock()
        backend.read.side_effect = [self.opened(), changed]
        with patch("beidou_pilot.shop._native_lifecycle_request", return_value={"request_id": "b" * 32}) as request, \
                patch("beidou_pilot.shop._lifecycle_identity_unchanged", return_value=True), \
                self.assertRaises(ClientError) as raised:
            close_shop(backend)
        self.assertEqual("shop_lifecycle_not_confirmed", raised.exception.code)
        self.assertEqual("unknown", raised.exception.details["lifecycle_result"])
        request.assert_called_once()

    def test_missing_shop_then_missing_window_chain_rechecks_without_reclosing(self):
        backend = Mock()
        backend.read.side_effect = [
            self.opened(), dict(self.closed(), unavailable=["shop"]),
            self.closed(), {"windows": [], "unavailable": ["window_chain"]},
            self.closed(), {"windows": [{"vtables": ["0xb3f13c"]}], "unavailable": []},
        ]
        with (
            patch("beidou_pilot.shop._native_lifecycle_request", return_value={}) as request,
            patch("beidou_pilot.shop._lifecycle_identity_unchanged", return_value=True),
            patch("beidou_pilot.shop.time.sleep"),
        ):
            self.assertTrue(close_shop(backend)["closed"])
        request.assert_called_once()

    def test_timeout_after_native_call_is_unknown_without_retry(self):
        backend = Mock()
        backend.read.return_value = self.opened()
        clock = [0.0]

        def sleep(seconds):
            clock[0] += seconds

        with (
            patch("beidou_pilot.shop._native_lifecycle_request", return_value={"request_id": "c" * 32}) as request,
            patch("beidou_pilot.shop._lifecycle_identity_unchanged", return_value=True),
            patch("beidou_pilot.shop.time.monotonic", side_effect=lambda: clock[0]),
            patch("beidou_pilot.shop.time.sleep", side_effect=sleep),
            self.assertRaises(ClientError) as raised,
        ):
            close_shop(backend)
        self.assertEqual("shop_lifecycle_not_confirmed", raised.exception.code)
        self.assertEqual("unknown", raised.exception.details["lifecycle_result"])
        request.assert_called_once()


if __name__ == "__main__":
    unittest.main()
