"""Prepare real packaged entry points and a fresh workbench for each offline scenario."""

from pathlib import Path
import os
import subprocess
import sys
import tempfile

from beidou_pilot.strategies import compile_strategy, read_strategy_file, split_script_header


TEST = Path(__file__).resolve().parent
BOT = TEST.parent
BUILD = BOT.parent / "tmp/bot-test-build"


def run(case: Path) -> None:
    print(f"MockClient: {case.name}", flush=True)
    source, _ = read_strategy_file(BOT / "agent_main.lua")
    with tempfile.TemporaryDirectory(dir=BUILD) as directory:
        extra = {"plugin_root": str(BOT), "plugin_package_root": str(BOT)}
        code = compile_strategy(source, {}, {"instance_id": "mock-client"}, extra, isolated_package=True)
        # One process can restart the controller with a new host handoff. Keep its real @tick header.
        header, body = split_script_header(code)
        code = (
            header
            + "\nlocal function entry()\n"
            + body
            + """
end
local package = entry()
for k, v in pairs(assert(loadfile("/work/bot/launch.lua", "t", {}))()) do package.context[k] = v end
return package
"""
        )
        Path(directory, "entry.lua").write_text(code, encoding="utf-8")
        env = {**os.environ, "RUN_ID": "mock-client", "TZ": "UTC"}
        result = subprocess.run([BUILD / "mock-client", BOT, case.resolve()], cwd=directory, env=env, timeout=60)
        if result.returncode:
            raise SystemExit(f"MockClient failed: {case} (exit {result.returncode})")


if __name__ == "__main__":
    cases = list(map(Path, sys.argv[1:])) or sorted((TEST / "client").glob("*.lua"))
    if not cases:
        raise SystemExit("No MockClient scenarios found")
    for scenario in cases:
        run(scenario)
