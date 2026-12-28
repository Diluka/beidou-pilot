"use client";

import { useId, useState } from "react";
import { TacticsPanel } from "./tactics-panel";
import { fleetExpired, useCoopView } from "./use-coop-view";
import type { FleetView } from "@/lib/fleet-view";

type Group = FleetView["groups"][number];
type PartyTab = number | "other";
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
  hunt_interrupted: "原狩猎仍在，等待执行反馈", tactics_busy: "战术存储忙，暂停分配并重新确认",
  identity_changed: "角色或任务已变化", members_changed: "成员已变化", bounds_conflict: "地图边界不一致",
  empty_band: "无法划分主区", band_unreachable: "无法到达主区", hold_timeout: "放键确认超时",
  activation_timeout: "分区确认超时", hold_unconfirmed: "放键未确认", unconfirmed: "回执未确认",
  previous_lease: "等待旧分区解除", lease_expired: "租期已失效", released: "分区已解除", rejected: "分区被拒绝",
  write_failed: "分配写入失败", publish_failed: "任务发布失败", backoff: "失败后等待重试", paused: "已暂停",
  expired: "分区已过期", shutdown: "服务已停止",
  strategy_changed: "分工已更新，等待旧分区解除", free: "自由行动，不分配责任区",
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
  const [open, setOpen] = useState(true);
  const status = useCoopView("fleet", environment, open);

  // A lease can expire between two one-second pushes. Keep the roster and
  // disclosure nodes for reading, never the grant or an actionable control.
  const [previous, setPrevious] = useState<FleetView | null>(null);
  const current = typeof status !== "string" && status.environment === environment ? status : null;
  const expired = open && status === fleetExpired && previous?.environment === environment;
  if (!expired && previous !== current) setPrevious(current);
  const fleet = expired ? previous : current;
  const online = !expired && fleet?.service === "online";
  const allGroups = fleet?.groups ?? [];
  const bots = new Map(fleet?.bots.map((bot) => [bot.id, bot]));
  const workbenches = new Map(roles.map((role) => [role.id, role]));
  const grouped = new Map(allGroups.flatMap(group => group.candidates.map(id => [id, group.partyId] as const)));
  const parties = new Set(allGroups.map(group => group.partyId));
  const others: string[] = [], unassigned: string[] = [];
  const ids = new Set<string>();
  if (selectedId) ids.add(selectedId);
  workbenches.forEach((role) => ids.add(role.id));
  bots.forEach((bot) => ids.add(bot.id));
  ids.forEach((id) => {
    if (grouped.has(id)) return;
    const bot = bots.get(id);
    if (bot?.partyId != null) parties.add(bot.partyId);
    else if (id === selectedId || workbenches.get(id)?.running || (bot && bot.reason !== "observation_stale")) unassigned.push(id);
    else others.push(id);
  });

  const panelId = useId();
  const tabs: PartyTab[] = Array.from(parties).sort((a, b) => a - b);
  if (unassigned.length || others.length) tabs.push("other");
  const [choice, setChoice] = useState<{ selectedId: string; tab: PartyTab } | null>(null);
  const manual = choice?.selectedId === selectedId && tabs.includes(choice.tab) ? choice : null;
  if (fleet && choice && !manual) setChoice(null);
  const active = manual?.tab ?? grouped.get(selectedId) ?? bots.get(selectedId)?.partyId ??
    (workbenches.get(selectedId)?.running ? "other" : tabs[0]);
  const groups = allGroups.filter(group => group.partyId === active);
  const stable = groups.filter(group => group.phase === "steady").length;
  const idle = !parties.size ? "暂无协同组" : active === "other" ? "未分组" : "本队未参与协同";
  const excluded = active === "other" ? unassigned : Array.from(ids).filter(id => !grouped.has(id) && bots.get(id)?.partyId === active);

  function member(id: string, group?: Group) {
    const bot = bots.get(id);
    const confirmed = online && group && bot?.partyId === group.partyId && bot.mapId === group.mapId &&
      ["attaching", "activating", "positioning", "steady"].includes(group.phase) && bot.result ? bot : null;
    const band = confirmed?.band;
    const role = workbenches.get(id);
    return (
      <li key={id} aria-current={id === selectedId ? "true" : undefined}>
        <span><strong>{id.split("/")[1]}{id === selectedId && " · 当前"}</strong>
          {bot?.characterId != null && ` #${bot.characterId}`}</span>
        <span>{expired ? "待刷新" : confirmed?.advisory ? "已确认建议" : confirmed?.result ? results[confirmed.result]
          : bot?.reason ? reasons.get(bot.reason) ?? bot.reason
          : group ? "候选" : role && !role.running ? "工作台未运行" : "未收到机器人状态"}</span>
        {group && <>
          <span className="fleet-area">{band ? <><code>{confirmed.advisory ? "建议区" : "主区"} [{band.x_min}, {band.x_max}{band.x_max_inclusive ? "]" : ")"}</code>
            {!confirmed.advisory && ` · 补位 ${band.assist_px} px`}</> : confirmed?.platform
            ? <code>{confirmed.advisory ? "建议平台" : "责任平台"} {confirmed.platform.platforms} · 地形 {confirmed.platform.terrain_version}</code> : "分区待确认"}</span>
          <span className="fleet-lease">{confirmed && confirmed.leaseMs !== null ? `租期剩余 ${elapsed(confirmed.leaseMs)}` : "租期 —"}</span>
          <span className="fleet-ack">{online && group.waiting.includes(id) ? "等待回执" : ""}</span>
        </>}
      </li>
    );
  }

  return (
    <details className="panel fleet-panel" open={open} onToggle={event => setOpen(event.currentTarget.open)}>
      <summary>
        <strong>协调器 · {environment === "live" ? "常驻服" : "开发服"}</strong>
        {fleet ? <>
          <span className={`pill ${online ? "online" : ""}`}>{expired ? "等待刷新" : services[fleet.service]}</span>
          <span className="fleet-age">{expired ? "状态已过期" : fleet.ageMs !== null ? `上次心跳 ${elapsed(fleet.ageMs)}前` : ""}</span>
          {fleet.owner && <span>{online ? "运行方" : "上次运行方"}：{fleet.owner === "web" ? "Web" : "CLI"}</span>}
          <strong className="fleet-state" data-steady={online && stable > 0}>{!online ? "协同状态未知" : !groups.length ? idle
            : groups.length === 1 ? phases[groups[0].phase] : stable ? `${stable} / ${groups.length} 组稳定协同`
            : `${groups.length} 组均未稳定`}</strong>
        </> : open && <span role="status">{typeof status === "string" ? status : "正在读取…"}</span>}
      </summary>
      {fleet && parties.size > 0 && <div className="command-tabs fleet-tabs" role="tablist" aria-label="协调器队伍"
        onKeyDown={event => {
          const index = tabs.indexOf(active);
          const next = event.key === "ArrowRight" ? (index + 1) % tabs.length
            : event.key === "ArrowLeft" ? (index + tabs.length - 1) % tabs.length
            : event.key === "Home" ? 0 : event.key === "End" ? tabs.length - 1 : -1;
          if (next < 0) return;
          event.preventDefault();
          setChoice({ selectedId, tab: tabs[next] });
          event.currentTarget.querySelectorAll("button")[next].focus();
        }}>
        {tabs.map(tab => (
          <button type="button" role="tab" key={tab} id={`${panelId}-${tab}`} aria-controls={panelId}
            className={active === tab ? "active" : ""} aria-selected={active === tab} tabIndex={active === tab ? 0 : -1}
            onClick={() => setChoice({ selectedId, tab })}>
            {tab === "other" ? "未分组" : fleet.partyNames[tab] ?? `队伍 #${tab}`}
          </button>
        ))}
      </div>}
      {fleet && <div className="fleet-body" id={panelId} role={parties.size ? "tabpanel" : undefined}
        aria-labelledby={parties.size ? `${panelId}-${active}` : undefined}>
        {fleet.error && <p className="hint warning">{fleet.error}</p>}
        {groups.map((group) => {
          const team = (online || expired) && fleet.tactics?.find(t => t.partyId === group.partyId && t.mapId === group.mapId);
          return (
            <section className="fleet-group" key={`${group.partyId}:${group.mapId}`}>
              <div className="fleet-heading fleet-overview">
                <strong>队伍 #{group.partyId} · 地图 {group.mapId}</strong>
                <strong className="fleet-state" data-steady={online && group.phase === "steady"}>{online ? phases[group.phase] : "仅候选"}</strong>
                <span>候选 {group.candidates.length} 人</span>
                <span>{online && group.generation !== null ? `第 ${group.generation} 轮 · 续租 ${group.renewals} 次` : "轮次 —"}</span>
                <span>{online && group.durationMs !== null ? `已持续 ${elapsed(group.durationMs)}` : "持续时间 —"}</span>
              </div>
              <p className={`fleet-note hint${expired || (group.reason && group.reason !== "free") ? " warning" : ""}`}>
                {expired ? "状态已过期，暂仅显示上次名册和战术" : group.reason
                  ? group.reason === "paused" ? "连续失败，已暂停重试" : reasons.get(group.reason) ?? group.reason
                  : `成员回执 · ${group.candidates.length} 人`}
                {online && group.retryInMs !== null && ` · ${elapsed(group.retryInMs)}后重试`}</p>
              <ul className="fleet-members">{group.candidates.map((id) => member(id, group))}</ul>
              {team && <TacticsPanel key={team.partyRef} environment={environment} team={team} bots={bots} expired={expired} />}
            </section>
          );
        })}
        {excluded.length > 0 && <section className="fleet-group fleet-excluded">
          <strong>未参与 · {excluded.length} 人</strong>
          <ul>{excluded.map((id) => member(id))}</ul>
        </section>}
        {!parties.size && !excluded.length && <p>暂无参与协同的机器人。</p>}
        {active === "other" && others.length > 0 && <details>
          <summary>其他工作台 · {others.length}</summary>
          <ul>{others.map((id) => member(id))}</ul>
        </details>}
      </div>}
    </details>
  );
}
