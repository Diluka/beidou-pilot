import { combatReason, mobTypeNames, type currentGoal } from "@/lib/quick-actions";
import type { BotActivity } from "@/lib/workbenches";

const phases: Record<string, string> = {
  starting: "准备狩猎", fight: "清理当前区域", travel: "前往下一群", scout: "探查刷怪点",
  wait: "等待目标", paused: "狩猎暂停", stopped: "狩猎已停止", observing: "狩猎进度更新较慢",
};

const tactics: Record<string, string> = {
  single: "单体攻击", area: "群体攻击", jump_throw: "跳镖", cross_platform: "跨台攻击", spacing: "拉开距离",
  clear_path: "清理挡路怪",
};

const reasons: Record<string, string> = {
  nearby: "先清附近的怪物", field_selected: "已选定下一群", better_field: "已改道前往更合适的怪群",
  field_moved: "怪群移动，已调整接战位置", airborne_timeout: "等待落地超时", on_rope_no_exit: "未找到离绳落点",
  field_empty: "原区域已空", route_blocked: "路线受阻", no_candidates: "暂时没有可到达的怪群",
  no_monsters: "暂未看到活怪，等待刷新", no_reachable_field: "看得到怪物，但暂时没有可到达的攻击位置",
  scouting: "查看其他平台", world_unavailable: "等待场景信息恢复", map_changed: "已离开原地图",
  character_dead: "角色已死亡", cancelled: "已取消", superseded: "已切换到新指令",
  character_changed: "当前角色已变化", session_changed: "机器人会话已变化", goal_cancelled: "已取消狩猎",
  movement_priority: "等待当前移动结束", terrain_unavailable: "等待地图地形信息恢复",
  progress_stale: "尚未收到最新狩猎进度，等待更新", executor_recheck: "等待移动和战斗重新确认",
  slow_updates: "本轮任务仍在，暂时无法确认当前动作",
  directive_unavailable: "无法发布狩猎指令，请检查机器人日志",
  executor_missing: "移动或战斗执行器未就绪", resource_unavailable: "暂时无法分配动作资源",
  handler_error: "狩猎指挥异常，请查看机器人日志", failed: "狩猎任务失败，请查看机器人日志",
};

const escortPhases: Record<string, string> = {
  travelling: "正在赶路", engaged: "正在应对挡路怪", waiting_position: "等待出手机会",
};
const escortReasons: Record<string, string> = {
  route_clear: "前方暂无挡路怪", movement_priority: "优先移动",
  out_of_range_x: "怪物不在横向射程内", out_of_range_y: "与怪物的高度差过大",
};

const combatPhases: Record<string, string> = {
  starting: "准备战斗", positioning: "正在走位", need_facing: "正在转身", need_position: "正在寻找站位",
  waiting_position: "等待站位", waiting_observation: "等待场景更新", engaged: "正在攻击",
};

const followPhases: Record<string, string> = {
  starting: "准备跟随", locating: "查找队友位置", tracking: "跟随移动", holding: "保持距离",
  waiting_observation: "等待位置更新", planning: "规划跨图路线", confirming: "重新确认队友位置",
  crossing: "跨图跟随 · 前往传送门", teleport: "使用超级传送", scroll: "使用回城卷",
};

const names = {
  idle: "待命中", move: "移动", follow: "跟随", hunt: "全图狩猎", combat: "战斗", escort: "沿途防御",
  maintenance: "角色维护", kpq: "废都组队任务", lpq: "时空裂缝组队任务", dead: "角色已死亡", busy: "主控忙碌",
};

const stages = {
  idle: "", starting: "准备中", active: "进行中", travel: "正在赶路", fight: "正在交战", wait: "等待中",
  paused: "已暂停", blocked: "操作受阻",
};

type Goal = NonNullable<ReturnType<typeof currentGoal>>;

function goalProgress(goal: Goal, targetName?: string | null) {
  if (goal.kind === "pending") {
    return <p className="hint">狩猎请求已受理，尚未读到进展。请勿重复提交。</p>;
  } else if (goal.kind === "follow") {
    const { phase, target, goal: map } = goal.progress;
    return <p><strong>{followPhases[phase] ?? "等待跟随状态"}</strong> · {target}{map && ` · 目标地图 ${map}`}</p>;
  } else {
    const { progress, targets, kind } = goal;
    const hunt = kind === "hunt" || kind === "last" ? progress : null;
    const { phase, reason, mobIds, skillId, targetId, attacks, hits } = progress;
    const rechecking = phase === "observing" || (phase === "paused" && (reason === "progress_stale" || reason === "executor_recheck"));
    const travelling = phase === "travel" || phase === "scout";
    const phaseText = hunt ? phases[phase] ?? "等待狩猎状态" : kind === "escort" ?
      escortPhases[phase] ?? "沿途防御" : combatPhases[phase] ?? "等待战斗状态";
    const reasonText = reason && ((hunt ? reasons[reason] : kind === "escort" ? escortReasons[reason] : null) ?? combatReason(reason));
    const facts = [
      hunt?.platform !== undefined && `平台 ${hunt.platform}`,
      hunt && phase === "fight" && `区内${mobIds ? "主攻" : "可选"} ${hunt.count} 只`,
      hunt && phase === "travel" && `目标区域${mobIds ? "主攻" : ""} ${hunt.count} 只`,
      travelling && hunt?.x !== undefined && `目的地 (${hunt.x}, ${hunt.y})`,
      travelling && hunt?.avoidDamage !== undefined && (hunt.avoidDamage ? "沿途防御" : "只赶路"),
      hunt?.hpFloor !== undefined && `HP 下限 ${Number((hunt.hpFloor * 100).toFixed(2))}%`,
    ].filter(Boolean);
    const actions = [
      hunt?.tactic && tactics[hunt.tactic] && `策略：${tactics[hunt.tactic]}`,
      skillId > 0 && (targets.skills.find(item => item.id === skillId)?.name ?? `技能 ${skillId}`),
      targetName || (targetId > 0 && (targets.mobs.find(item => item.objectId === targetId)?.label ?? `怪物 ${targetId}`)),
    ].filter(Boolean);
    return <>
      <p><strong>{phaseText}</strong>{reasonText && ` · ${reasonText}`}</p>
      {mobIds && <p className="hint">主攻：{mobTypeNames(mobIds, targets.mobTypes)}</p>}
      {!rechecking && <>
        {facts.length > 0 && <p className="hint">{facts.join(" · ")}</p>}
        {actions.length > 0 && <p>{actions.join(" · ")}</p>}
        {(kind !== "escort" || attacks > 0 || hits > 0) && <p className="goal-counts">
          {(kind !== "escort" || attacks > 0) && `已请求攻击 ${attacks} 次`}
          {hits > 0 && ` · 观察到目标掉血 ${hits} 次`}
        </p>}
      </>}
    </>;
  }
}

export default function GoalPanel({ goal, activity, stale, ready, reason }: {
  goal: Goal | null; activity?: BotActivity | null; stale: boolean; ready: boolean; reason?: string | null;
}) {
  if (stale || !ready) {
    const message = stale ? "原生采样过期，等待更新。" : reason === "state_stale" ? "主控心跳已过期，暂时无法确认活动。" :
      reason === "command_handoff" ? "正在交接主控，等待新主控回报。" : reason === "map_unavailable" ? "等待角色进入地图。" :
      reason === "script_not_running" ? "主控未运行。" : "等待角色和主控就绪。";
    return <section className="panel goal-panel" aria-labelledby="goal-title">
      <h2 id="goal-title">Bot 当前活动</h2>
      <p role="status" className={stale || reason === "state_stale" ? "hint warning" : "hint"}>{message}</p>
    </section>;
  }

  // 活动是本次实际动作，专项进度可能仍属于维护前的目标。沿途防御归属移动。
  const progress = goal && goal.kind !== "last" && goal.kind !== "pending" ? goal.kind : null;
  const matches = !activity || activity.kind === (progress === "escort" ? "move" : progress);
  const pending = goal?.kind === "pending" && (!activity || activity.kind === "hunt");
  const kind = matches && progress ? progress : activity?.kind;
  const detail = matches && progress ? goal : null;
  const target = activity?.phase === "fight" ? activity.target?.name : null;
  const warning = !pending && (!kind || kind === "dead" || activity?.phase === "blocked" || activity?.phase === "paused");
  const updated = activity && new Date(activity.checkedAt);
  return <section className="panel goal-panel" aria-labelledby="goal-title">
    <header><h2 id="goal-title">Bot 当前活动</h2>
      {updated && <time dateTime={updated.toISOString()}>更新于 {updated.toLocaleTimeString("zh-CN", { hour12: false })}</time>}
    </header>
    <div role="status">
      <div className="activity-line">
        <span className={`activity-label${warning ? " caution" : kind === "idle" ? " idle" : ""}`}>
          {pending ? "等待狩猎回报" : kind ? names[kind] : "活动未知"}
        </span>
        {!pending && !detail && activity && activity.phase !== "idle" && <span>
          {activity.kind === "dead" ? "等待复活" : stages[activity.phase]}{target && ` · ${target}`}
        </span>}
      </div>
      {detail && goalProgress(detail, target)}
      {!kind && goal?.kind !== "pending" && <p className="hint">主控已就绪，暂时读不到当前动作。可查看「运行日志 → 机器人事件」。</p>}
      {activity?.phase === "blocked" && <p className="hint">请在「运行日志 → 机器人事件」中查看受阻原因。</p>}
      {goal?.kind === "pending" && goalProgress(goal)}
      {activity && <p className="activity-location">
        <svg aria-hidden="true" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
          <path d="M20 10c0 5-8 12-8 12S4 15 4 10a8 8 0 1 1 16 0Z"/><circle cx="12" cy="10" r="2.5"/>
        </svg>
        {activity.mapName || `地图 ${activity.mapId}`}{activity.channel && ` · 频道 ${activity.channel}`}
      </p>}
    </div>
    {goal?.kind === "last" && <details className="activity-history">
      <summary>上次目标 · 全图狩猎</summary>
      {goalProgress(goal)}
    </details>}
  </section>;
}
