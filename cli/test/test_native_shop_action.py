"""原生商店交易 v2/v3、Tick 一次性输入及共用门禁合同。"""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class NativeShopActionContract(unittest.TestCase):
    def test_offline_cpp_protocol_contract(self) -> None:
        compiler = shutil.which("g++") or shutil.which("clang++")
        if compiler is None:
            self.skipTest("没有可用的 C++ 编译器")
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "native-shop-action-contract"
            subprocess.run(
                [
                    compiler,
                    "-std=c++17",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-I" + str(root / "beidou-ijl15/ezorsia"),
                    "-I" + str(root / "shared/lua-runtime"),
                    str(root / "cli/test/native_shop_action_contract.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)

    def test_cli_uses_exclusive_dispatch_and_checks_equipment_and_window_before_sending(self) -> None:
        source = (Path(__file__).resolve().parents[2] / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
        start = source.index("BeiDouBridge::NativeShopAction::Tick(")
        end = source.index("BeiDouBridge::NativeSkillUp::Tick(", start)
        self.assertIn("DispatchNativeShop(request, false, reason, quote)", source[start:end])
        lane = source[source.index("bool DispatchNativeShop(") : source.index("bool DeliverTickTransaction(")]

        self.assertLess(lane.index("CaptureState(native)"), lane.index("NativeShopEquipmentGuardMatches("))
        self.assertLess(lane.index("NativeShopEquipmentGuardMatches("), lane.index("NativeShopWindowMatches("))
        self.assertLess(lane.index("NativeShopWindowMatches("), lane.index("SendNativeShop("))

    def test_dispatch_revalidates_before_native_entry(self) -> None:
        compiler = shutil.which("g++") or shutil.which("clang++")
        if compiler is None:
            self.skipTest("没有可用的 C++ 编译器")
        root = Path(__file__).resolve().parents[2]
        bridge = (root / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
        # Compile the actual shared dispatch with synthetic observations and no game/Windows calls.
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            production = []
            for start, end in (
                (
                    "const MapleControl::Value& Member(const MapleControl::Value& object, const std::string& name) {",
                    "std::string Quote(",
                ),
                ("struct NativeDispatchScope {", "bool DeliverTickItem("),
                ("bool TickShopMatches(", "bool DeliverTickTransaction("),
            ):
                pos = bridge.index(start)
                production.append(bridge[pos : bridge.index(end, pos)])
            (work / "dispatch_shop.inc").write_text("\n".join(production))
            executable = work / "tick-shop-dispatch"
            subprocess.run(
                [
                    compiler,
                    "-std=c++14",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    f"-I{work}",
                    f"-I{root / 'beidou-ijl15/ezorsia'}",
                    f"-I{root / 'shared/lua-runtime'}",
                    str(root / "cli/test/native_tick_input_contract.cpp"),
                    str(root / "shared/lua-runtime/Observation.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)

    def test_tick_uses_the_same_dispatch_gates_and_consumes_once(self) -> None:
        source = (Path(__file__).resolve().parents[2] / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
        dispatch = source.split("bool DeliverTickTransaction(", 1)[1].split("bool DeliverTickAction(", 1)[0]
        tick = dispatch.split("} else if (kind == ActionKind::ShopTrade) {", 1)[1].split("} else if", 1)[0]
        self.assertLess(tick.index("input.TakeDispatch(now)"), tick.index("DispatchNativeShop(request, true"))
        self.assertIn('input.result.effect = sent ? "unknown" : "rejected";', tick)
        lane = source[source.index("bool DispatchNativeShop(") : source.index("bool DeliverTickTransaction(")]
        self.assertIn("tickInput.ContinuousReleased()", lane)
        self.assertIn("!NativeShopInputIdle(state)", lane)
        self.assertLess(lane.index("TickShopMatches("), lane.index("NativeShopEquipmentGuardMatches("))
        self.assertGreaterEqual(lane.count("Expired(request, UnixMilliseconds())"), 2)
        self.assertLess(lane.index("TickTransactionIdentityMatches()"), lane.index("result.dispatched = true"))
        self.assertIn("transactionInput.result.shopQuote = quote;", lane)
        shared = source[source.index("bool SendNativeShop(") : source.index("// Native AutoAp entry points")]
        self.assertEqual(shared.count("nativeShopSend("), 1)
        self.assertLess(shared.index("if (!beforeSend())"), shared.index("nativeShopSend("))


if __name__ == "__main__":
    unittest.main()
