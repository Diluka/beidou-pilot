"""Contract for the opt-in outgoing packet trace used by protocol collection."""

from pathlib import Path
import unittest


class PacketTraceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.source = (
            Path(__file__).parents[2] / "beidou-ijl15" / "ezorsia" / "SelectCharMacFix.cpp"
        ).read_text(encoding="utf-8")

    def test_trace_is_opt_in(self) -> None:
        self.assertIn("MAPLE_BRIDGE_TRACE_OPCODES", self.source)
        self.assertIn("if (opcodes.empty() || packet == nullptr", self.source)

    def test_default_trace_covers_center_and_talk_opcodes(self) -> None:
        for opcode in ("0x009C", "0x003A", "0x003C", "0x003D"):
            self.assertIn(opcode, self.source)

    def test_trace_runs_after_rewrite_and_before_send(self) -> None:
        hook = self.source.split("SendPacket_Hook", 1)[1]
        self.assertLess(hook.index("RewriteSelectCharMacList"), hook.index("TraceOutgoingPacket"))
        self.assertLess(hook.index("TraceOutgoingPacket"), hook.index("g_SendPacket"))

    def test_trace_log_fields(self) -> None:
        for field in ("opcode=0x", "len=", "data=", "packets.log"):
            self.assertIn(field, self.source)


if __name__ == "__main__":
    unittest.main()
