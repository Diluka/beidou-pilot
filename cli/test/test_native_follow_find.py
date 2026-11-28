"""离线验证原生 follow Find 身份解析与发包门控。"""
from pathlib import Path
import subprocess
import tempfile
import unittest


class NativeFollowFindContract(unittest.TestCase):
    def test_protocol_and_send_gate(self):
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory(prefix="native-follow-find-") as directory:
            binary = Path(directory) / "contract"
            subprocess.run([
                "g++", "-std=c++14", "-Wall", "-Wextra", "-Werror", "-pedantic",
                f"-I{root / 'beidou-ijl15/ezorsia'}",
                str(root / "cli/test/native_follow_find_contract.cpp"), "-o", str(binary),
            ], check=True)
            subprocess.run([str(binary)], check=True, timeout=10)
