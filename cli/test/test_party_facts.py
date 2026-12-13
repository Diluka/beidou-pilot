"""Exercise the GUI's current-party observation, independently of the client."""

from pathlib import Path
import subprocess
import tempfile
import unittest


class PartyFactsTests(unittest.TestCase):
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
