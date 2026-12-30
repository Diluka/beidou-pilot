#!/usr/bin/env bash
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
BUILD_DIR="$ROOT/tmp/bot-test-build"
make -s -j2 -f bot/test/Makefile
PYTHONPATH=cli python3 -B bot/test/run_client.py "$@"
if (( $# )); then exit 0; fi

# Independent algorithms and file protocols run outside the Bot, one Lua VM per suite.
export LUA_PATH='bot/?.lua;bot/?/init.lua;;'
"$BUILD_DIR/lua" bot/test/run.lua
"$BUILD_DIR/lua" bot/test/shared/run.lua
"$BUILD_DIR/lua" bot/test/observation/run.lua
"$BUILD_DIR/lua" bot/test/preview.lua
for suite in bot/test/test_*.lua; do
    if [[ $suite == bot/test/test_support.lua ]]; then
        "$BUILD_DIR/lua" "$suite" "$(mktemp -d "$BUILD_DIR/support.XXXXXX")"
    else
        "$BUILD_DIR/lua" "$suite"
    fi
done
