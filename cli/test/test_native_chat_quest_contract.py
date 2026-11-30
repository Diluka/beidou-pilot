"""原生聊天 #任务 固定槽请求/回复协议的源码合同。"""

from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "beidou-ijl15/ezorsia/NativeChatReply.cpp"
HEADER = ROOT / "beidou-ijl15/ezorsia/NativeChatReply.h"


class NativeChatQuestContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.source = SOURCE.read_text(encoding="utf-8")
        cls.header = HEADER.read_text(encoding="utf-8")

    def test_source_keeps_utf8_bom_for_msvc(self) -> None:
        self.assertTrue(SOURCE.read_bytes().startswith(b"\xef\xbb\xbf"))

    def test_resolved_quest_action_queues_empty_or_named_selector_and_acknowledges(self) -> None:
        branch = re.search(
            r'if \(action == "quest"\).*?\n    }\n    if \(action == "skills"\)',
            self.source,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(branch)
        text = branch.group(0)
        self.assertIn("ChatShortcuts::Resolve(shortcutConfig, verbUtf8, action)", self.source)
        self.assertIn("selector = GbkToUtf8(argument)", text)
        self.assertIn("WriteQuestRequest(senderUtf8, selector)", text)
        self.assertIn('reply("任务请求已受理")', text)
        self.assertIn('reply("任务请求队列已满，稍后重试")', text)
        self.assertNotIn('WriteBotCommand("quest"', text)

    def test_request_publication_uses_unique_atomic_no_replace_files(self) -> None:
        request = self.source[self.source.index("bool WriteQuestRequest"):self.source.index("std::vector<std::string> QuestReplyParts")]
        self.assertIn("UniquePublicationId", request)
        self.assertIn("CREATE_NEW", request)
        self.assertIn("FlushFileBuffers", request)
        self.assertIn("MOVEFILE_WRITE_THROUGH", request)
        self.assertNotIn("MOVEFILE_REPLACE_EXISTING", request)
        command = self.source[self.source.index("bool WriteBotCommand"):self.source.index("const MapleControl::Value* Member")]
        self.assertIn('base + ".processing"', command)
        self.assertIn("CREATE_NEW", command)
        self.assertNotIn("MOVEFILE_REPLACE_EXISTING", command)

    def test_request_uses_fixed_slots_and_utf8_fields(self) -> None:
        self.assertIn('const std::string directory = "Z:\\\\work\\\\bot\\\\quest"', self.source)
        for suffix in ('.request"', '.processing"', '.reply"'):
            self.assertIn(suffix, self.source)
        self.assertIn('"id=" + requestId + "\\nsender=" + QuestField(senderUtf8)', self.source)
        self.assertIn('"\\nselector=" + QuestField(selectorUtf8) + "\\ncreated_ms="', self.source)
        self.assertIn('"\\nrun_id=" + runId + "\\n"', self.source)
        self.assertIn('EnvironmentValue("RUN_ID")', self.source)
        self.assertIn("GetEnvironmentVariableA(name, &value[0], size)", self.source)
        self.assertIn("MOVEFILE_WRITE_THROUGH", self.source)

    def test_reply_reads_sender_and_multiline_message_then_polls_from_tick(self) -> None:
        self.assertIn('content.compare(0, 7, "run_id=") == 0', self.source)
        self.assertIn('content.compare(createdStart, 11, "created_ms=") == 0', self.source)
        self.assertIn('content.compare(senderStart, 7, "sender=") == 0', self.source)
        self.assertIn('content.compare(messageStart, 8, "message=") == 0', self.source)
        self.assertIn('runId != currentRun', self.source)
        self.assertIn('now - created > 300000ULL', self.source)
        self.assertIn("std::string message = content.substr(messageStart + 8)", self.source)
        self.assertIn("constexpr std::size_t kQuestReplyBytes = 100", self.source)
        self.assertIn("struct PendingQuestReply", self.source)
        self.assertIn("pending.parts[pending.next], pending.sender", self.source)
        self.assertIn("++pending.next", self.source)
        self.assertIn("if (!QueueQuestReply(pending)) return", self.source)
        self.assertRegex(self.source, r"void Tick\(\) \{[^}]*\bPollQuestReply\(\);\n    ReportSummonOutcome\(\);")
        self.assertIn("quest-supervisor replies", self.header)

    def test_help_advertises_task_usage_without_one_oversized_line(self) -> None:
        self.assertIn("#技能 #任务 #帮助", self.source)
        self.assertIn("#任务 [ID或名称]", self.source)
        help_lines = re.findall(r'reply\("([^"]*#(?:任务|跟随|过来)[^"]*)"\);', self.source)
        self.assertTrue(help_lines)
        self.assertTrue(all(len(line.encode("gbk")) <= 120 for line in help_lines))


if __name__ == "__main__":
    unittest.main()
