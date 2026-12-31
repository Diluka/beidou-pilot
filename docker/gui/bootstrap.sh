#!/bin/bash
set -euo pipefail
umask 077

export DISPLAY=:97 WINEPREFIX="$CLIENT_ROOT/runtime/prefix" WINEARCH=win32 WINEDEBUG="${WINEDEBUG:--all}"
export BEIDOU_QUEST_ROOT="${BEIDOU_QUEST_ROOT:-$CLIENT_ROOT/bot/quest}"
export BEIDOU_SUPPLY_ROOT="${BEIDOU_SUPPLY_ROOT:-$CLIENT_ROOT/bot/supply}"
export WINEDLLOVERRIDES='ijl15=n,b;mscoree,mshtml='
run_dir="$CLIENT_ROOT/runtime/runs/$RUN_ID"
mkdir -p -- "$run_dir" "$WINEPREFIX" "$CLIENT_ROOT/runtime/bridge"
# Heat belongs to the role volume, not the current run's CLIENT_ROOT.
# Prepare the observer's output directory as the GUI user.
if ! mkdir -p -- /work/bot/maps; then
  echo '{"event":"observer_directory_unavailable","id":"resident-map-heat"}' >&2
fi
rm -rf -- "$CLIENT_ROOT/client"
/opt/beidou/prepare-client.sh /client "$CLIENT_ROOT/client" /opt/beidou-pilot/native/ijl15.dll

desktop_pids=()
cleanup() {
  status=$?
  trap - EXIT TERM INT
  if [ -n "${quest_supervisor_pid:-}" ] && kill -0 "$quest_supervisor_pid" 2>/dev/null; then
    kill "$quest_supervisor_pid"
  fi
  if [ -n "${supply_supervisor_pid:-}" ] && kill -0 "$supply_supervisor_pid" 2>/dev/null; then
    kill "$supply_supervisor_pid"
  fi
  if ! wineserver -k; then
    echo 'Failed to stop the Wine processes in this instance prefix.' >&2
    status=1
  fi
  for child in "${desktop_pids[@]}"; do
    if kill -0 "$child" 2>/dev/null; then
      kill "$child"
    fi
  done
  wait
  exit "$status"
}
trap cleanup EXIT
trap 'exit 0' TERM INT

Xvfb :97 -screen 0 1920x1080x24 -nolisten tcp >"$run_dir/xvfb.log" 2>&1 &
xvfb_pid=$!
desktop_pids+=("$xvfb_pid")
until xdpyinfo >/dev/null 2>&1; do
  kill -0 "$xvfb_pid"
  sleep 0.1
done
xfwm4 --compositor=off >"$run_dir/window-manager.log" 2>&1 &
wm_pid=$!
desktop_pids+=("$wm_pid")
/opt/VirtualGL/bin/vglrun -d egl glxinfo -B >"$run_dir/renderer.log" 2>&1
wineboot -u >>"$run_dir/wine.log" 2>&1
wine regedit /S /opt/beidou/chinese-fontlink.reg >>"$run_dir/wine.log" 2>&1
# 第一份授权必须在任何消费者启动前就绪。交接期间也要继续同步权限。
python3 -m beidou_pilot.management_sync --once
python3 -m beidou_pilot.management_sync >>"$run_dir/management.log" 2>&1 &
management_pid=$!
desktop_pids+=("$management_pid")
python3 -m beidou_pilot.quest_supervisor >>"$run_dir/quest-supervisor.log" 2>&1 &
quest_supervisor_pid=$!
desktop_pids+=("$quest_supervisor_pid")
python3 -m beidou_pilot.supply_supervisor >>"$run_dir/supply-supervisor.log" 2>&1 &
supply_supervisor_pid=$!
desktop_pids+=("$supply_supervisor_pid")
if [ "${BEIDOU_WORKBENCH_ENV:-}" = dev ] || [ "${BEIDOU_WORKBENCH_ENV:-}" = live ]; then
  python3 -m beidou_pilot.agent_routes >>"$run_dir/agent-routes.log" 2>&1 &
  routes_pid=$!
  desktop_pids+=("$routes_pid")
fi

cd "$CLIENT_ROOT/client"
/opt/VirtualGL/bin/vglrun -d egl wine explorer /desktop=beidou,1920x1080 BeiDou.exe >>"$run_dir/wine.log" 2>&1 &
game_pid=$!
# 仅登记退出清理，不参与下方必需进程检查。离线、鉴权失败或适配器退出均不重启游戏。
if [ "${BEIDOU_COOP:-0}" = 1 ]; then
  PYTHONPATH="/opt/bot-link:$PYTHONPATH" python3 -P -m beidou_pilot.bot_link >>"$run_dir/bot-link.log" 2>&1 &
  desktop_pids+=("$!")
fi
while true; do
  if ! kill -0 "$game_pid" 2>/dev/null; then
    wait "$game_pid"
    exit 0
  fi
  # 对多个 PID 一起执行 kill -0，任一存活就可能返回成功。授权同步停止时不能继续使用旧授权。
  kill -0 "$management_pid"
  kill -0 "$quest_supervisor_pid"
  kill -0 "$supply_supervisor_pid"
  kill -0 "$xvfb_pid"
  kill -0 "$wm_pid"
  if [ -n "${routes_pid:-}" ]; then kill -0 "$routes_pid"; fi
  sleep 0.2
done
