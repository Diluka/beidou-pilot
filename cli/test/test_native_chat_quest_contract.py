"""验证原生聊天收件边界和异步任务回信。"""

from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "beidou-ijl15/ezorsia/NativeChatReply.cpp"


class NativeChatQuestContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.source = SOURCE.read_text(encoding="utf-8")

    def test_source_keeps_utf8_bom_for_msvc(self) -> None:
        self.assertTrue(SOURCE.read_bytes().startswith(b"\xef\xbb\xbf"))

    def test_party_messages_keep_their_roster_until_dispatch(self) -> None:
        # The native queue drains after Lua returns. The roster lifetime itself is exercised in party_facts_contract.
        send = self.source.split("bool SendChat(", 1)[1].split("void OnPacket(", 1)[0]
        self.assertIn("const auto generation = NativeParty::Generation();", send)
        self.assertRegex(send, r"Enqueue\(\s*NativeChatQueue::Channel::Party, body, \{\},\s*\[generation\]")
        self.assertIn("return NativeParty::Generation() == generation;", send)

    def test_only_deliver_to_current_reader(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / "chat-inbox"
            subprocess.run(
                [
                    "g++",
                    "-std=c++14",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    f"-I{ROOT / 'shared/lua-runtime'}",
                    f"-I{SOURCE.parent}",
                    str(ROOT / "shared/lua-runtime/Observation.cpp"),
                    str(Path(__file__).with_name("chat_inbox_contract.cpp")),
                    "-o",
                    str(binary),
                ],
                check=True,
                timeout=30,
            )
            subprocess.run([str(binary)], check=True, timeout=5)

    def test_reply_reads_sender_and_multiline_message_then_polls_from_tick(self) -> None:
        self.assertIn('content.compare(0, 7, "run_id=") == 0', self.source)
        self.assertIn('content.compare(createdStart, 11, "created_ms=") == 0', self.source)
        self.assertIn('content.compare(senderStart, 7, "sender=") == 0', self.source)
        self.assertIn('content.compare(messageStart, 8, "message=") == 0', self.source)
        self.assertIn("runId != currentRun", self.source)
        self.assertIn("now - created > 300000ULL", self.source)
        self.assertIn("std::string message = content.substr(messageStart + 8)", self.source)
        self.assertIn("constexpr std::size_t kQuestReplyBytes = 100", self.source)
        self.assertIn("struct PendingQuestReply", self.source)
        self.assertIn("pending.parts[pending.next], pending.sender", self.source)
        self.assertIn("++pending.next", self.source)
        self.assertIn("if (!QueueQuestReply(pending)) return", self.source)
        self.assertRegex(self.source, r"void Tick\(\) \{[^}]*\bPollQuestReply\(\);")


if __name__ == "__main__":
    unittest.main()
