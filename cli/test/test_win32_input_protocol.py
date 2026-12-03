"""Compile and run the native Win32 input protocol contract."""

from pathlib import Path
import subprocess
import tempfile
import unittest


class Win32InputProtocolTests(unittest.TestCase):
    def test_parse_and_encode(self) -> None:
        source = Path(__file__).with_name("native_win32_input_protocol.cpp")
        with tempfile.TemporaryDirectory() as temporary:
            executable = Path(temporary) / "win32-input-protocol"
            subprocess.run(
                ["g++", "-std=c++14", "-Wall", "-Wextra", "-Werror", str(source), "-o", str(executable)],
                check=True,
                timeout=15,
            )
            subprocess.run([str(executable)], check=True, timeout=5)


if __name__ == "__main__":
    unittest.main()
