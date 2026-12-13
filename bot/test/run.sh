#!/usr/bin/env bash
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD_DIR="$ROOT/tmp/bot-test-build"
mkdir -p "$BUILD_DIR"

(
    cd "$ROOT/third_party/lua"
    gcc -DLUA_USE_LINUX -O0 \
        -o "$BUILD_DIR/lua" \
        $(ls *.c | grep -vE '^(luac|onelua|ltests)\.c$') \
        -lm -ldl
)

cd "$ROOT"
"$BUILD_DIR/lua" bot/test/run.lua
"$BUILD_DIR/lua" bot/legacy/test/run.lua
"$BUILD_DIR/lua" bot/test/agent_manager.lua
"$BUILD_DIR/lua" bot/test/test_coordination.lua
"$BUILD_DIR/lua" bot/test/test_hunt_band.lua
"$BUILD_DIR/lua" bot/test/test_combat_band.lua
"$BUILD_DIR/lua" bot/test/test_maintenance.lua
"$BUILD_DIR/lua" bot/test/test_agent_equipment.lua
"$BUILD_DIR/lua" bot/test/test_commerce.lua
"$BUILD_DIR/lua" bot/test/test_condition_catalog.lua
"$BUILD_DIR/lua" bot/test/test_condition_skills.lua
"$BUILD_DIR/lua" bot/test/test_condition.lua
