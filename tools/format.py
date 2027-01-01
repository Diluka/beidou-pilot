#!/usr/bin/env python3
"""按自维护源码白名单运行固定版本格式器；本地与 CI 共用此入口。"""

import argparse
import json
from pathlib import Path
import shutil
import subprocess


SOURCES = {
    "ruff": (
        "tools/format.py",
        "bot/test/run_client.py",
        "cli/test/test_shop.py",
        "cli/test/test_native_shop.py",
        "cli/beidou_pilot/cli.py",
        "cli/beidou_pilot/bot_start.py",
        "cli/test/test_bot_start.py",
        "cli/beidou_pilot/client_actions.py",
        "cli/beidou_pilot/client_service.py",
        "cli/beidou_pilot/client_views.py",
        "cli/beidou_pilot/chat_facts.py",
        "cli/beidou_pilot/catalog.py",
        "cli/beidou_pilot/game_info.py",
        "cli/test/test_game_info.py",
        "cli/beidou_pilot/scene_facts.py",
        "cli/beidou_pilot/quest_catalog.py",
        "cli/beidou_pilot/quest_supervisor.py",
        "cli/test/test_scene_facts.py",
        "cli/test/test_quest_catalog.py",
        "cli/test/test_quest_supervisor.py",
        "cli/test/test_catalog_skill.py",
        "cli/beidou_pilot/control.py",
        "cli/beidou_pilot/projection.py",
        "cli/test/test_client_actions.py",
        "cli/test/test_client_service.py",
        "cli/test/test_client_views.py",
        "cli/beidou_pilot/dialogs.py",
        "cli/beidou_pilot/ui_workflow.py",
        "cli/beidou_pilot/inventory_ui.py",
        "cli/beidou_pilot/window_ui.py",
        "cli/beidou_pilot/center_workflow.py",
        "cli/test/test_ui_workflow.py",
        "cli/beidou_pilot/recovery.py",
        "cli/beidou_pilot/strategies.py",
        "cli/beidou_pilot/strategy_scene.py",
        "cli/beidou_pilot/events.py",
        "cli/beidou_pilot/map_recording.py",
        "cli/test/test_map_recording.py",
        "cli/test/test_native_remote_attacks.py",
        "cli/test/test_party_facts.py",
        "cli/beidou_pilot/quick_party.py",
        "cli/test/test_quick_party.py",
        "cli/beidou_pilot/notifications.py",
        "cli/beidou_pilot/engines/notifications.py",
        "cli/beidou_pilot/engines/interaction.py",
        "cli/test/test_recovery.py",
        "cli/test/test_strategies.py",
        "cli/test/test_tick_runtime.py",
        "cli/test/test_native_action_state.py",
        "cli/test/test_gui_motion.py",
        "cli/test/test_gui_death.py",
        "cli/test/test_motion_compare.py",
        "cli/test/test_bridge_physics.py",
        "tools/motion_compare.py",
        "tools/observer/observe_clients.py",
        "tools/safe_platforms.py",
        "cli/test/test_safe_platforms.py",
        "cli/test/test_tick_cli.py",
        "cli/test/test_tick_gui_input.py",
        "cli/test/test_native_observations.py",
        "cli/test/test_events.py",
        "cli/test/test_notifications.py",
        "cli/test/test_catalog_resources.py",
        "cli/test/test_img_resources.py",
        "cli/test/test_scene_terrain.py",
        "cli/test/test_gui_scene_terrain.py",
        "cli/test/test_gui_skill_data.py",
        "cli/test/test_gui_mob_template.py",
    ),
    "clang-format": (
        "shared/lua-runtime/*.cpp",
        "shared/lua-runtime/*.h",
        "beidou-ijl15/ezorsia/AgentBridge.cpp",
        "beidou-ijl15/ezorsia/LoginAction.cpp",
        "beidou-ijl15/ezorsia/LoginAction.h",
        "beidou-ijl15/ezorsia/LoginActionProtocol.h",
        "beidou-ijl15/ezorsia/AgentBridge.h",
        "beidou-ijl15/ezorsia/NativeKeyInput.h",
        "beidou-ijl15/ezorsia/NativeKeyUnion.h",
        "beidou-ijl15/ezorsia/NativeTickInput.h",
        "beidou-ijl15/ezorsia/NativeActionState.h",
        "beidou-ijl15/ezorsia/NativeKeyBindings.h",
        "beidou-ijl15/ezorsia/NativeItemUse.h",
        "beidou-ijl15/ezorsia/NativeSkillUse.h",
        "beidou-ijl15/ezorsia/NativeObservation.cpp",
        "beidou-ijl15/ezorsia/NativeObservation.h",
        "beidou-ijl15/ezorsia/NativeShopAction.h",
        "beidou-ijl15/ezorsia/NativeShopActionProtocol.h",
        "beidou-ijl15/ezorsia/NativeEquipment.h",
        "beidou-ijl15/ezorsia/NativeEquipAction.h",
        "beidou-ijl15/tests/native_shop_*.cpp",
        "beidou-ijl15/tests/native_equipment.cpp",
        "beidou-ijl15/ezorsia/NativeMotion.cpp",
        "beidou-ijl15/ezorsia/NativeMotion.h",
        "beidou-ijl15/ezorsia/NativeMobHp.h",
        "beidou-ijl15/ezorsia/NativeRemoteAttacks.h",
        "beidou-ijl15/ezorsia/NativeLocalAttacks.h",
        "beidou-ijl15/ezorsia/NativeDeath.h",
        "beidou-ijl15/ezorsia/NativeSceneTerrain.cpp",
        "beidou-ijl15/ezorsia/NativeSceneTerrain.h",
        "beidou-ijl15/ezorsia/NativeImgNode.h",
        "beidou-ijl15/ezorsia/NativeSkillData.cpp",
        "beidou-ijl15/ezorsia/NativeMobTemplate.cpp",
        "beidou-ijl15/ezorsia/ObserveNotifications.cpp",
        "beidou-ijl15/ezorsia/NativePartyFacts.h",
        "beidou-ijl15/ezorsia/NativeParty.h",
        "beidou-ijl15/ezorsia/NativeParty.cpp",
        "cli/test/party_facts_contract.cpp",
        "beidou-ijl15/ezorsia/NativeBuffs.cpp",
        "beidou-ijl15/ezorsia/NativeBuffs.h",
        "beidou-ijl15/ezorsia/NativeChatQueue.cpp",
        "beidou-ijl15/ezorsia/NativeChatQueue.h",
        "beidou-ijl15/ezorsia/NativeChatReply.cpp",
        "beidou-ijl15/ezorsia/NativeChatReply.h",
        "cli/test/*_contract.cpp",
        "bot/test/mock_client.cpp",
    ),
    "stylua": (
        "shared/scripts/examples/*.lua",
        "shared/scripts/calibration/*.lua",
        "bot/test/mock_client.lua",
        "bot/test/kpq_fixture.lua",
        "bot/test/client/*.lua",
    ),
}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="只检查，不写源码")
    mode.add_argument("--write", action="store_true", help="整理白名单内源码")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    versions = json.loads((root / "tools/format_versions.json").read_text())
    commands = {
        "ruff": ["format", "--config", str(root / "ruff.toml"), *(["--check"] if args.check else [])],
        "clang-format": [
            "--style=file:" + str(root / ".clang-format"),
            *(["--dry-run", "--Werror"] if args.check else ["-i"]),
        ],
        "stylua": ["--config-path", str(root / "stylua.toml"), "--verify", *(["--check"] if args.check else [])],
    }
    for name in SOURCES:
        if shutil.which(name) is None:
            parser.error(f"缺少 {name}，安装版本 {versions[name]}；见 docs/FORMATTING.md。")
        version = subprocess.run([name, "--version"], check=True, text=True, capture_output=True).stdout
        if versions[name] not in version.split():
            parser.error(f"{name} 版本须为 {versions[name]}，当前为 {version.strip()}。")
    failed = False
    for name, patterns in SOURCES.items():
        files = (
            subprocess.check_output(
                ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", *patterns], cwd=root
            )
            .decode()
            .split("\0")
        )
        files = sorted(set(files) - {""})
        print(f"{name}: {len(files)} files", flush=True)
        result = subprocess.run([name, *commands[name], *files], cwd=root)
        failed = failed or result.returncode != 0
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
