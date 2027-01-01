"""离线运行生产 NPC 派发，替代 Win32 和客户端边界。"""

from pathlib import Path
import subprocess
import tempfile
import unittest


class TickNpc(unittest.TestCase):
    def test_modal_dispatch_and_page_identity(self) -> None:
        root = Path(__file__).resolve().parents[2]
        host = root / "beidou-ijl15/ezorsia"
        source = (host / "AgentBridge.cpp").read_text()
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            production = []
            for start, end in (
                (
                    "BeiDouBridge::NativeTickNpc::Conversation tickConversation;",
                    "BeiDouBridge::NativeKeyUnion nativeKeys",
                ),
                ("struct NativeDispatchScope {", "bool DeliverTickItem("),
                ("struct PendingScriptCenterClick {", "bool TickScriptCenter() {"),
                ("void ReleaseTickNpcButton(", "bool DeliverTickInput() {"),
            ):
                pos = source.index(start)
                production.append(source[pos : source.index(end, pos)])
            (work / "dispatch_npc.inc").write_text("\n".join(production))
            executable = work / "npc"
            subprocess.run(
                [
                    "g++",
                    "-std=c++14",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    f"-I{work}",
                    f"-I{host}",
                    f"-I{root / 'shared/lua-runtime'}",
                    str(root / "cli/test/native_tick_npc_contract.cpp"),
                    str(root / "shared/lua-runtime/Observation.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)
