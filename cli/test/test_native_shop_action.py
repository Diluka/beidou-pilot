"""原生商店交易 v2/v3/v4 线协议与原生门禁合同。"""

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
                    str(root / "cli/test/native_shop_action_contract.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)

    def test_v4_uses_scoped_gate_and_final_native_idle_without_changing_shop_checks(self) -> None:
        source = (Path(__file__).resolve().parents[2] / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
        start = source.index("BeiDouBridge::NativeShopAction::Tick(")
        end = source.index("BeiDouBridge::NativeSkillUp::Tick(", start)
        lane = source[start:end]

        self.assertGreaterEqual(lane.count("request.workflowToken.empty()"), 2)
        self.assertIn("tickRuntime.WorkflowInputIdle(request.workflowToken, request.character, request.scene)", lane)
        self.assertIn("NativeShopLifecycleInputIdle(", lane)
        self.assertIn("state, request.workflowToken, request.character, request.scene", " ".join(lane.split()))
        self.assertLess(lane.index("WorkflowInputIdle("), lane.index("CaptureState(native)"))
        self.assertLess(lane.index("CaptureState(native)"), lane.index("NativeShopLifecycleInputIdle("))
        self.assertLess(lane.index("NativeShopLifecycleInputIdle("), lane.index("NativeShopEquipmentGuardMatches("))
        self.assertLess(lane.index("NativeShopEquipmentGuardMatches("), lane.index("NativeShopWindowMatches("))
        self.assertLess(lane.index("NativeShopWindowMatches("), lane.index("SendNativeShop("))
        self.assertIn('reason = "shop_action_busy_or_scene_changed"', lane)
        self.assertIn('reason = "shop_action_state_changed"', lane)


if __name__ == "__main__":
    unittest.main()
