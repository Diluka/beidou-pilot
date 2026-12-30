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
"$BUILD_DIR/lua" bot/test/shared/run.lua
"$BUILD_DIR/lua" bot/test/quest/run.lua
"$BUILD_DIR/lua" bot/test/observation/run.lua
"$BUILD_DIR/lua" bot/test/agent_manager.lua
"$BUILD_DIR/lua" bot/test/test_dialog_recovery.lua "$(mktemp -d "$BUILD_DIR/dialog-recovery.XXXXXX")"
"$BUILD_DIR/lua" bot/test/test_drop_item.lua
KPQ_DIR=$(mktemp -d "$BUILD_DIR/kpq.XXXXXX")
for case in bot/test/test_kpq_*.lua; do "$BUILD_DIR/lua" "$case" "$KPQ_DIR"; done
"$BUILD_DIR/lua" bot/test/test_hunt_field_yield.lua
"$BUILD_DIR/lua" bot/test/test_hunt_terminal.lua
"$BUILD_DIR/lua" bot/test/test_chat_text.lua
CHAT_DIR=$(mktemp -d "$BUILD_DIR/chat.XXXXXX")
mkdir -p "$CHAT_DIR"/queue/{done,rejected,move-results} "$CHAT_DIR"/{quest,supply}
RUN_ID=chat-test "$BUILD_DIR/lua" bot/test/test_chat.lua "$CHAT_DIR"
"$BUILD_DIR/lua" bot/test/test_find_player.lua "$(mktemp -d "$BUILD_DIR/find-player.XXXXXX")"
"$BUILD_DIR/lua" bot/test/test_coordination.lua
"$BUILD_DIR/lua" bot/test/test_support.lua "$(mktemp -d "$BUILD_DIR/support.XXXXXX")"
"$BUILD_DIR/lua" bot/test/test_hunt_band.lua
"$BUILD_DIR/lua" bot/test/test_hunt_observations.lua
"$BUILD_DIR/lua" bot/test/test_hunt_heat.lua
"$BUILD_DIR/lua" bot/test/test_hunt_trends.lua "$(mktemp -d "$BUILD_DIR/hunt-trends.XXXXXX")"
"$BUILD_DIR/lua" bot/test/test_hunt_priority.lua
"$BUILD_DIR/lua" bot/test/test_hunt_rotation.lua
"$BUILD_DIR/lua" bot/test/preview.lua
SAMPLE_DIR=$(mktemp -d "$BUILD_DIR/hunt-sampling.XXXXXX")
mkdir -p "$SAMPLE_DIR"/queue/{done,rejected,move-results}
"$BUILD_DIR/lua" bot/test/test_hunt_sampling.lua "$SAMPLE_DIR"
"$BUILD_DIR/lua" bot/test/test_combat_band.lua
"$BUILD_DIR/lua" bot/test/test_physical_profiles.lua
"$BUILD_DIR/lua" bot/test/test_maintenance.lua
"$BUILD_DIR/lua" bot/test/test_return_budget.lua
"$BUILD_DIR/lua" bot/test/test_agent_equipment.lua
"$BUILD_DIR/lua" bot/test/test_commerce.lua
"$BUILD_DIR/lua" bot/test/test_shop_session.lua
"$BUILD_DIR/lua" bot/test/test_condition_catalog.lua
"$BUILD_DIR/lua" bot/test/test_condition_skills.lua
"$BUILD_DIR/lua" bot/test/test_condition.lua
"$BUILD_DIR/lua" bot/test/test_receiver_support.lua "$(mktemp -d "$BUILD_DIR/receiver-support.XXXXXX")"
"$BUILD_DIR/lua" bot/test/test_battlefield.lua "$(mktemp -d "$BUILD_DIR/battlefield.XXXXXX")"
"$BUILD_DIR/lua" bot/test/test_round_trip.lua
"$BUILD_DIR/lua" bot/test/test_displacement.lua
"$BUILD_DIR/lua" bot/test/test_opportunity.lua "$(mktemp -d "$BUILD_DIR/opportunity.XXXXXX")"
"$BUILD_DIR/lua" bot/test/test_hunt_position.lua
"$BUILD_DIR/lua" bot/test/test_field_view.lua
"$BUILD_DIR/lua" bot/test/test_redistribute.lua
"$BUILD_DIR/lua" bot/test/test_verdict.lua
"$BUILD_DIR/lua" bot/test/test_outcome.lua
