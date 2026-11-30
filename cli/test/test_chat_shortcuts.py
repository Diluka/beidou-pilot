"""Compile and run the shared native chat alias parser contract."""

from pathlib import Path
import subprocess
import tempfile
import unittest


class ChatShortcutsTests(unittest.TestCase):
    def test_global_aliases_preserve_defaults_and_reject_conflicts(self) -> None:
        source = Path(__file__).with_name("chat_shortcuts_contract.cpp")
        native = source.parents[2] / "beidou-ijl15" / "ezorsia"
        for name in ("NativeChatReply.cpp", "ChatShortcuts.h"):
            self.assertTrue(
                (native / name).read_bytes().startswith(b"\xef\xbb\xbf"),
                f"{name} must mark UTF-8 for the Win32 CP936 build",
            )
        with tempfile.TemporaryDirectory() as temporary:
            executable = Path(temporary) / "chat-shortcuts-contract"
            subprocess.run(
                ["g++", "-std=c++14", "-Wall", "-Wextra", "-Werror", str(source), "-o", str(executable)],
                check=True,
                timeout=15,
            )
            subprocess.run([str(executable)], check=True, timeout=5)
