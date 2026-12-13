"""原生时钟合同：单帧多个角色步、完整帧边界和独立的桥统计。"""

import json
from pathlib import Path
import subprocess
import tempfile
import unittest


class NativeHostProfileTests(unittest.TestCase):
    def test_complete_update_breakdown(self):
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as temporary:
            executable = Path(temporary) / "host-profile"
            subprocess.run(
                [
                    "g++",
                    "-std=c++14",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    f"-I{root / 'beidou-ijl15/ezorsia'}",
                    str(root / "cli/test/native_host_profile_contract.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            result = json.loads(subprocess.check_output([str(executable)]))
        self.assertEqual((result["seq"], result["max_steps"], result["total_steps"]), (3, 3570, 3571))
        self.assertEqual(result["bridge"], {"last_us": 3000, "total_us": 22000, "max_us": 16000})
        self.assertEqual(result["original"]["total_us"], 163603000)
