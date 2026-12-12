"use client";

import { useState } from "react";
import type { MoveKind } from "@/lib/contracts";
import { attackSkillChoices, combatReason, type MoveTargets } from "@/lib/quick-actions";

export type MovePreference = {
  avoidDamage: true;
  skillId?: number;
};

const escortPhases: Record<string, string> = {
  travelling: "正在赶路", engaged: "正在应对挡路怪", waiting_position: "等待出手机会",
};
const escortReasons: Record<string, string> = {
  route_clear: "前方暂无挡路怪", movement_priority: "优先移动",
  out_of_range_x: "怪物不在横向射程内", out_of_range_y: "与怪物的高度差过大",
};

export default function MoveForm({ disabled, targets, run }: {
  disabled: boolean;
  targets: MoveTargets | null;
  run: (kind: MoveKind, target: string, preference?: MovePreference) => void;
}) {
  const [selected, setSelected] = useState("");
  const [avoidDamage, setAvoidDamage] = useState(false);
  const [skillText, setSkillText] = useState("");
  const escort = targets?.escort;
  const options = targets?.options ?? [];
  const first = options.length > 0 ? `${options[0].kind}:${options[0].target}` : "";
  const value = options.some((option) => `${option.kind}:${option.target}` === selected) ? selected : first;
  const current = options.find((option) => `${option.kind}:${option.target}` === value) ?? null;
  const skill = attackSkillChoices(targets, skillText);
  const invalidSelection = avoidDamage && !!skillText && !!skill.unavailable;
  const canStart = !disabled && !!current && !invalidSelection;

  return (
    <form className="move-form" onSubmit={(event) => {
      event.preventDefault();
      if (!canStart) return;
      if (!avoidDamage) run(current.kind, current.target);
      else run(current.kind, current.target, { avoidDamage: true, ...(skill.skillId && { skillId: skill.skillId }) });
    }}>
      <select id="move-target" aria-label="目的地" value={value} disabled={disabled || !targets}
        onChange={(event) => setSelected(event.target.value)}>
        {!targets && <option value="">等待当前地图对象发布…</option>}
        {targets && options.length === 0 && <option value="">当前地图没有可选对象</option>}
        {targets && options.length > 0 && (
          <>
            <optgroup label="NPC">
              {options.filter((option) => option.kind === "npc").map((option) => (
                <option key={`npc:${option.target}`} value={`npc:${option.target}`}>{option.label}</option>
              ))}
            </optgroup>
            <optgroup label="玩家">
              {options.filter((option) => option.kind === "player").map((option) => (
                <option key={`player:${option.target}`} value={`player:${option.target}`}>{option.label}</option>
              ))}
            </optgroup>
            <optgroup label="平台">
              {options.filter((option) => option.kind === "platform").map((option) => (
                <option key={`platform:${option.target}`} value={`platform:${option.target}`}>{option.label}</option>
              ))}
            </optgroup>
            <optgroup label="传送门">
              {options.filter((option) => option.kind === "portal").map((option) => (
                <option key={`portal:${option.target}`} value={`portal:${option.target}`}>{option.label}</option>
              ))}
            </optgroup>
          </>
        )}
      </select>
      <div className="move-preference">
        <label className="build-option">
          <input type="checkbox" checked={avoidDamage} disabled={disabled} onChange={(event) => setAvoidDamage(event.target.checked)} />
          尽量不受伤害
        </label>
        {avoidDamage && (
          <div className="preference-fields">
            <label className="field-label">
              攻击技能
              <select value={skillText} disabled={disabled}
                onChange={(event) => setSkillText(event.target.value)}>
                {skill.options.map((option) => (
                  <option key={option.value} value={option.value} disabled={option.disabled}>{option.label}</option>
                ))}
              </select>
            </label>
          </div>
        )}
        {avoidDamage && <p className="hint">只处理前方挡路怪，不追怪。优先到达目的地，不保证无伤。</p>}
        {avoidDamage && !escort && skill.unavailable && <p className="hint warning">
          {combatReason(skill.unavailable)}。{skillText ? "请改为自动选择或另选技能。" : "当前只赶路，技能可用后再出手。"}
        </p>}
        {avoidDamage && !escort && !skillText && targets && targets.autoSkillId === undefined && !skill.unavailable && (
          <p className="hint warning">客户端未报告自动选技结果。没有可用技能时只赶路。</p>
        )}
        {escort && <p className="hint" role="status">
          {escortPhases[escort.phase] ?? "沿途防御"}
          {escort.reason && `：${escortReasons[escort.reason] ?? combatReason(escort.reason)}`}
          {escort.skillId > 0 && ` · ${targets.skills.find((item) => item.id === escort.skillId)?.name ?? escort.skillId}`}
          {escort.targetId > 0 && ` · ${targets.mobs.find((mob) => mob.objectId === escort.targetId)?.label ?? `怪物 ${escort.targetId}`}`}
          {escort.attacks > 0 && ` · 已请求攻击 ${escort.attacks} 次`}
          {escort.hits > 0 && ` · 观察到目标掉血 ${escort.hits} 次`}
        </p>}
      </div>
      <button disabled={!canStart}>前往</button>
    </form>
  );
}
