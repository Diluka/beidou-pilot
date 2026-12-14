"""Exercise the GUI's current-party observation, independently of the client."""

from pathlib import Path
import subprocess
import tempfile
import unittest


class PartyFactsTests(unittest.TestCase):
    def test_native_party_checks_management_only_on_pending_actions(self):
        # The GUI dispatch unit depends on the Windows client. Check its wiring separately from the C++ contract.
        source = (Path(__file__).resolve().parents[2] / "beidou-ijl15/ezorsia/NativeParty.cpp").read_text()
        self.assertIn(r'"Z:\\work\\bot\\config.conf"', source)
        tick = source.split("void Tick(", 1)[1]
        self.assertLess(tick.index("party.TakeInvitation(actor)"), tick.index("if (CheckManagement()) return;"))
        self.assertLess(tick.index("if (CheckManagement()) return;"), tick.index("AcceptNotification(id)"))
        self.assertLess(tick.index("request.Parse(line)"), tick.index("reason = CheckManagement();"))
        self.assertIn("if (!reason) reason = request.Check(", tick)
        self.assertIn("if (!reason && !SendPartyPacket(", tick)
        legacy = source.split("void LegacyCommand(", 1)[1].split("} // namespace", 1)[0]
        self.assertLess(
            legacy.index("if (commands.empty() || CheckManagement()) return;"), legacy.index("SendPartyPacket(")
        )
        self.assertIn("if (reason) commands.clear();", source)

    def test_roster_lifetime(self):
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory(prefix="party-facts-") as temporary:
            executable = Path(temporary) / "party"
            runtime = root / "shared/lua-runtime"
            subprocess.run(
                [
                    "g++",
                    "-std=c++14",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-pedantic",
                    f"-I{root / 'beidou-ijl15/ezorsia'}",
                    f"-I{runtime}",
                    root / "cli/test/party_facts_contract.cpp",
                    runtime / "Observation.cpp",
                    "-o",
                    executable,
                ],
                check=True,
            )
            subprocess.run([executable], check=True, timeout=10, cwd=temporary)
