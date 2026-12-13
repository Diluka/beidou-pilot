"use client";

import { useEffect, useState } from "react";
import type { FleetView } from "@/lib/fleet-view";

type Group = FleetView["groups"][number];
const services = {
  online: "心跳正常", stopped: "已停止", stale: "心跳过期", absent: "暂无心跳", error: "服务异常",
};
const phases = {
  standby: "待命", attaching: "等待放键", activating: "正在分区", positioning: "正在入区",
  steady: "稳定协同", detaching: "解除分区中", unknown: "协同状态未知",
};
const results = { hold: "已放键", positioning: "入区中", active: "已到位" };
const reasons = new Map(Object.entries({
  unsupported: "机器人不支持协同", disabled: "已关闭自动协同", not_hunting: "未执行狩猎",
  not_running: "执行任务未运行", safety_exit: "生命值过低或已死亡", local_override: "本地任务接管",
  not_joined: "未组队", party_unknown: "无法确认队伍", party_unconfirmed: "队伍名册不一致",
  member_count: "同队同图需 2–6 名候选", peer_unconfirmed: "未确认彼此可见", incomplete: "同图玩家列表不完整",
  observation_stale: "机器人状态缺失或过期", heartbeat_stale: "服务心跳过期", stabilizing: "等待连续两次确认",
  identity_changed: "角色或任务已变化", members_changed: "成员已变化", bounds_conflict: "地图边界不一致",
  empty_band: "无法划分主区", band_unreachable: "无法到达主区", hold_timeout: "放键确认超时",
  activation_timeout: "分区确认超时", hold_unconfirmed: "放键未确认", unconfirmed: "回执未确认",
  previous_lease: "等待旧分区解除", lease_expired: "租期已失效", released: "分区已解除", rejected: "分区被拒绝",
  write_failed: "分配写入失败", publish_failed: "任务发布失败", backoff: "失败后等待重试", paused: "已暂停",
  expired: "分区已过期", shutdown: "服务已停止",
}));

function elapsed(ms: number) {
  if (ms < 1000) return `${ms} 毫秒`;
  if (ms < 60000) return `${(ms / 1000).toFixed(1)} 秒`;
  return `${Math.floor(ms / 60000)} 分钟`;
}

export default function FleetPanel({ environment, roles, selectedId }: {
  environment: FleetView["environment"];
  roles: { id: string; running: boolean }[];
  selectedId: string;
}) {
  const [status, setStatus] = useState<FleetView | string>("正在读取…");

  useEffect(() => {
    let active = true;
    let request: AbortController;
    let next: number, expiry: number, timeout: number;
    async function poll() {
      const started = Date.now();
      request = new AbortController();
      timeout = window.setTimeout(() => request.abort(), 3000);
      try {
        const response = await fetch(`/api/fleet/${environment}`, { cache: "no-store", signal: request.signal });
        const body = await response.json() as { ok: boolean; fleet?: FleetView };
        if (!active) return;
        const view = body.fleet;
        if (!response.ok || !body.ok || view?.environment !== environment) throw new Error("协调器状态读取失败");
        // 不能等下一次请求返回才撤掉旧分区；传输耗时也计入有效期。
        window.clearTimeout(expiry);
        const remaining = view.validForMs - (Date.now() - started);
        const expire = () => setStatus("状态已过期，等待刷新");
        if (view.service !== "online") setStatus(view);
        else if (remaining > 0) {
          setStatus(view);
          expiry = window.setTimeout(expire, remaining);
        } else expire();
      } catch {
        if (!active) return;
        window.clearTimeout(expiry);
        setStatus(request.signal.aborted ? "读取超时，将自动重试" : "读取失败，将自动重试");
      }
      window.clearTimeout(timeout);
      next = window.setTimeout(poll, 1000);
    }
    void poll();
    return () => {
      active = false;
      request.abort();
      window.clearTimeout(timeout);
      window.clearTimeout(expiry);
      window.clearTimeout(next);
    };
  }, [environment]);

  const fleet = typeof status !== "string" && status.environment === environment ? status : null;
  const online = fleet?.service === "online";
  const groups = fleet?.groups ?? [];
  const stable = groups.filter((group) => group.phase === "steady").length;
  const bots = new Map(fleet?.bots.map((bot) => [bot.id, bot]));
  const workbenches = new Map(roles.map((role) => [role.id, role]));
  const grouped = new Set(groups.flatMap((group) => group.candidates));
  const others: string[] = [], excluded: string[] = [];
  const ids = new Set<string>();
  if (selectedId) ids.add(selectedId);
  workbenches.forEach((role) => ids.add(role.id));
  bots.forEach((bot) => ids.add(bot.id));
  ids.forEach((id) => {
    if (grouped.has(id)) return;
    const bot = bots.get(id);
    if (id === selectedId || workbenches.get(id)?.running || (bot && bot.reason !== "observation_stale")) excluded.push(id);
    else others.push(id);
  });

  function member(id: string, group?: Group) {
    const bot = bots.get(id);
    const confirmed = online && group && ["attaching", "activating", "positioning", "steady"].includes(group.phase)
      && bot?.result ? bot : null;
    const band = confirmed?.band;
    const role = workbenches.get(id);
    return (
      <li key={id} aria-current={id === selectedId ? "true" : undefined}>
        <strong>{id.split("/")[1]}{id === selectedId && " · 当前"}</strong>
        {bot?.characterId != null && <span>#{bot.characterId}</span>}
        {confirmed?.result ? <span>{results[confirmed.result]}</span>
          : bot?.reason ? <span>{reasons.get(bot.reason) ?? bot.reason}</span>
          : group ? <span>候选</span>
          : <span>{role && !role.running ? "工作台未运行" : "未收到机器人状态"}</span>}
        {band && <>
          <code>主区 [{band.x_min}, {band.x_max}{band.x_max_inclusive ? "]" : ")"}</code>
          <span>补位 {band.assist_px} px</span>
        </>}
        {confirmed && confirmed.leaseMs !== null && <span>租期剩余 {elapsed(confirmed.leaseMs)}</span>}
      </li>
    );
  }

  return (
    <details className="panel fleet-panel" open>
      <summary>
        <strong>协调器 · {environment === "live" ? "常驻服" : "开发服"}</strong>
        {fleet ? <>
          <span className={`pill ${online ? "online" : ""}`}>{services[fleet.service]}</span>
          {fleet.ageMs !== null && <span>上次心跳 {elapsed(fleet.ageMs)}前</span>}
          <span>{fleet.enabled ? "已启用 Web 托管" : "未启用 Web 托管"}</span>
          {fleet.owner && <span>{online ? "运行方" : "上次运行方"}：{fleet.owner === "web" ? "Web" : "CLI"}</span>}
          <strong className="fleet-state" data-steady={online && stable > 0}>{!online ? "协同状态未知" : !groups.length ? "暂无协同组"
            : groups.length === 1 ? phases[groups[0].phase] : stable ? `${stable} / ${groups.length} 组稳定协同`
            : `${groups.length} 组均未稳定`}</strong>
        </> : <span role="status">{typeof status === "string" ? status : "正在读取…"}</span>}
      </summary>
      {fleet && <div className="fleet-body">
        {fleet.error && <p className="hint warning">{fleet.error}</p>}
        {groups.map((group) => (
          <section className="fleet-group" key={`${group.partyId}:${group.mapId}`}>
            <div className="fleet-heading">
              <strong>队伍 #{group.partyId} · 地图 {group.mapId}</strong>
              <strong className="fleet-state" data-steady={online && group.phase === "steady"}>{online ? phases[group.phase] : "仅候选"}</strong>
              <span>候选 {group.candidates.length} 人</span>
              {online && group.generation !== null && <span>第 {group.generation} 轮 · 续租 {group.renewals} 次</span>}
              {online && group.durationMs !== null && <span>已持续 {elapsed(group.durationMs)}</span>}
            </div>
            {group.reason && <p className="hint warning">{group.reason === "paused" ? "连续失败，已暂停重试" : reasons.get(group.reason) ?? group.reason}
              {online && group.retryInMs !== null && ` · ${elapsed(group.retryInMs)}后重试`}</p>}
            {online && group.waiting.length > 0 && <p>等待回执：{group.waiting.map((id) => id.split("/")[1]).join("、")}</p>}
            <ul>{group.candidates.map((id) => member(id, group))}</ul>
          </section>
        ))}
        {excluded.length > 0 && <section className="fleet-group">
          <strong>未参与 · {excluded.length} 人</strong>
          <ul>{excluded.map((id) => member(id))}</ul>
        </section>}
        {!groups.length && !excluded.length && <p>暂无参与协同的机器人。</p>}
        {others.length > 0 && <details>
          <summary>其他工作台 · {others.length}</summary>
          <ul>{others.map((id) => member(id))}</ul>
        </details>}
      </div>}
    </details>
  );
}
