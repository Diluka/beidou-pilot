"""Compile and run the ordinary-shop native request contracts."""

import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class NativeShopTests(unittest.TestCase):
    def compile_and_run(self, name):
        source = ROOT / "beidou-ijl15" / "tests" / name
        with tempfile.TemporaryDirectory() as temporary:
            executable = pathlib.Path(temporary) / "test"
            subprocess.run(
                [
                    "g++",
                    "-std=c++17",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-I",
                    str(ROOT / "shared/lua-runtime"),
                    str(source),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True)

    def test_protocol(self):
        self.compile_and_run("native_shop_protocol.cpp")

    def test_transport(self):
        self.compile_and_run("native_shop_transport.cpp")

    def test_trade_source_has_no_desktop_submission(self):
        source = (ROOT / "cli/beidou_pilot/shop.py").read_text()
        trade = source.split("def _trade(", 1)[1]
        self.assertNotIn("click_window", trade)
        self.assertNotIn("click_control", trade)
        self.assertNotIn("backend.desktop", trade)
        self.assertIn("_native_trade_request", trade)

    def test_native_adapter_requires_focus_and_restores_rejected_sell_list(self):
        source = (ROOT / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
        shop = source[source.index("bool NativeShopWindowMatches") : source.index("// Native AutoAp entry points")]
        self.assertIn("focused != request.window", shop)
        self.assertIn('reason = "shop_window_not_focused"', shop)
        self.assertIn("ExceedsProceedsLimit(request, quote)", shop)
        self.assertIn('reason = "shop_sell_proceeds_limit"', shop)
        self.assertGreaterEqual(shop.count("restoreSellList();"), 9)


if __name__ == "__main__":
    unittest.main()
