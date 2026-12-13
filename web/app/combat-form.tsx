"use client";

import { useState, type ReactNode } from "react";
import type { CombatMode, MobPreference } from "@/lib/contracts";
import { attackSkillChoices, combatReason, maxMobTypes, mobTypeNames, type MobType, type MoveTargets, type QuickContext } from "@/lib/quick-actions";

export type CombatPreference = MobPreference & {
  mode: CombatMode;
  halfWidth: number;
  halfHeight: number;
  objectIds?: string;
  skillId?: number;
  hpFloor?: number;
};

function positiveInteger(text: string): number | null {
  if (!/^[0-9]{1,10}$/.test(text.trim())) return null;
  const value = Number(text);
  return Number.isSafeInteger(value) && value > 0 ? value : null;
}

export type MobSelection = { control: ReactNode; valid: boolean; preference: MobPreference };

export default function CombatForm({ disabled, targets, quick, huntTab, renderHunt, run }: {
  disabled: boolean;
  targets: MoveTargets | null;
  quick: QuickContext;
  huntTab: boolean;
  renderHunt: (selection: MobSelection, showHunt: () => void) => ReactNode;
  run: (preference: CombatPreference) => void;
}) {
  const [mode, setMode] = useState<CombatMode | "hunt">(huntTab || (targets?.hunt && targets.hunt.phase !== "stopped")
    ? "hunt" : "area_continuous");
  // 保存选定的模板和名称，不依赖任何一只活怪的寿命。外层按运行、角色、地图重建。
  const [selected, setSelected] = useState<MobType[]>([]);
  const [halfWidth, setHalfWidth] = useState("200");
  const [halfHeight, setHalfHeight] = useState("120");
  const [objectId, setObjectId] = useState("");
  const [skillText, setSkillText] = useState("");
  const [hpFloorText, setHpFloorText] = useState("");
  const fullMap = huntTab || mode === "hunt";
  const modeField = <label className="field-label">
    战斗模式
    <select value={mode} disabled={disabled} onChange={(event) => setMode(event.target.value as CombatMode | "hunt")}>
      <option value="area_continuous">区域连续（清当前区域）</option>
      <option value="area_single">区域锁定（锁定一个目标）</option>
      <option value="objects">指定怪物</option>
      <option value="hunt" disabled={!targets?.huntSupported}>全图（持续狩猎）{targets?.huntSupported ? "" : " · 需新版机器人"}</option>
    </select>
  </label>;
  const current = targets && targets.mapId === quick.mapId && targets.characterId === quick.characterId;
  const types = current ? targets.mobTypes : undefined;
  const selectedIds = new Set(selected.map((item) => item.templateId));
  const choices = new Map(types?.map((item) => [item.templateId, item]));
  for (const item of selected) {
    if (!choices.has(item.templateId)) choices.set(item.templateId, { ...item, count: 0 });
  }
  const valid = !selected.length || !!types;
  const preference: MobPreference = selected.length && current
    ? { mobIds: selected.map((item) => item.templateId).join(","), mapId: targets.mapId } : {};
  const control = types || selected.length ? (
    <fieldset className="mob-preference" disabled={disabled}>
      <legend>主攻怪物（可多选）</legend>
      <div className="mob-summary">
        <span>{selected.length ? `已选 ${selected.length} 种` : "未选，不限类型"}</span>
        {selected.length > 0 && <button type="button" onClick={() => setSelected([])}>清空选择</button>}
      </div>
      {!valid ? <p className="hint warning">正在等待当前地图的怪物类型，已保留选择。</p> : (
        <div className="mob-choices">
          {Array.from(choices.values(), (item) => {
            const { templateId, count, name } = item;
            const checked = selectedIds.has(templateId);
            return <label className={checked ? "checked" : ""} key={templateId} title={`模板 ${templateId}`}>
              <input type="checkbox" checked={checked} disabled={!checked && selected.length >= maxMobTypes}
                onChange={() => setSelected(checked ? selected.filter((entry) => entry.templateId !== templateId) : [...selected, item])} />
              <span>{name || `怪物 ${templateId}`}</span>
              <small>{count ? `${count} 只` : "待刷新"}</small>
            </label>;
          })}
          {!choices.size && <p className="hint">暂未读到本图的怪物类型。</p>}
        </div>
      )}
      {selected.length >= maxMobTypes && <p className="hint">已选满 {maxMobTypes} 种，请先取消一项再选。</p>}
      <p className="hint">{fullMap ? "勾选后只为这些类型选场、追击，刷新后继续。" : "勾选后只追击选区内这些类型，本轮结束不等刷新。"}
        其他怪物挡路、阻碍出手或被群攻覆盖时可能被顺带攻击。</p>
    </fieldset>
  ) : null;
  if (fullMap) return <div className="combat-form full-map">
    {!huntTab && modeField}
    {renderHunt({ control, valid, preference }, () => setMode("hunt"))}
  </div>;
  const mobs = targets?.mobs ?? [];
  const skills = targets?.skills ?? [];
  const selectedObject = objectId || String(mobs[0]?.objectId ?? "");
  const width = positiveInteger(halfWidth);
  const height = positiveInteger(halfHeight);
  const { options, skillId, unavailable } = attackSkillChoices(targets, skillText);
  const hpFloor = hpFloorText.trim() === "" ? null : Number(hpFloorText);
  const regionValid = mode === "objects" || (width !== null && height !== null && width >= 16 && width <= 2000 && height >= 16 && height <= 1000);
  const objectsValid = mode !== "objects" || mobs.some((mob) => String(mob.objectId) === selectedObject);
  const matches = !selected.length ? mobs : mobs.filter((mob) => mob.templateId && selectedIds.has(mob.templateId));
  const offsets = matches.flatMap((mob) => mob.offset ? [mob.offset] : []);
  const count = mode !== "objects" && regionValid && width && height && targets && offsets.length === matches.length &&
    (!selected.length || (valid && mobs.every((mob) => mob.templateId)))
    ? offsets.filter((offset) => offset.x <= width && offset.y <= height).length : null;
  const nearest = count === 0 ? offsets.sort((a, b) => Math.hypot(a.x, a.y) - Math.hypot(b.x, b.y))[0] : null;
  const hpValid = hpFloor === null || (Number.isFinite(hpFloor) && hpFloor >= 0 && hpFloor <= 1);
  const canStart = !disabled && regionValid && objectsValid && hpValid && !unavailable && (mode === "objects" || valid) &&
    (!targets?.mobTypes || current);
  const combat = targets?.combat;
  const phases: Record<string, string> = {
    starting: "准备战斗", positioning: "正在走位", need_facing: "正在转身", need_position: "正在寻找站位",
    waiting_position: "等待站位", waiting_observation: "等待场景更新", engaged: "正在攻击",
  };

  function submit() {
    if (mode === "hunt") return;
    const command: CombatPreference = {
      mode, halfWidth: mode === "objects" ? 200 : width ?? 200, halfHeight: mode === "objects" ? 120 : height ?? 120,
      ...(mode === "objects" ? { objectIds: selectedObject } : preference),
    };
    if (skillId !== undefined) command.skillId = skillId;
    if (hpFloor !== null) command.hpFloor = hpFloor;
    run(command);
  }

  return (
    <form className="combat-form" onSubmit={(event) => {
      event.preventDefault();
      if (canStart) submit();
    }}>
      {modeField}
      {mode !== "objects" && control}
      {targets?.mobTypes && !current && <p className="hint warning">等待当前角色和地图的目标列表更新。</p>}
      {mode === "objects" ? (
        <label className="field-label">
          怪物
          <select value={selectedObject} disabled={disabled || mobs.length === 0}
            onChange={(event) => setObjectId(event.target.value)}>
            {!objectsValid && objectId && <option value={objectId}>所选怪物已离开，请重新选择</option>}
            {targets === null && <option value="">等待当前地图怪物发布…</option>}
            {targets !== null && mobs.length === 0 && <option value="">当前没有可选的怪物</option>}
            {mobs.map((mob) => (
              <option key={mob.objectId} value={String(mob.objectId)}>
                {mob.hpPercent === null ? mob.label : `${mob.label} · ${mob.hpPercent.toFixed(0)}%`}
              </option>
            ))}
          </select>
        </label>
      ) : (
        <div className="preference-fields">
          <label className="field-label">
            区域半宽
            <input value={halfWidth} inputMode="numeric" disabled={disabled} onChange={(event) => setHalfWidth(event.target.value)} />
          </label>
          <label className="field-label">
            区域半高
            <input value={halfHeight} inputMode="numeric" disabled={disabled} onChange={(event) => setHalfHeight(event.target.value)} />
          </label>
        </div>
      )}
      <div className="preference-fields">
        <label className="field-label">
          攻击技能
          <select value={skillText} disabled={disabled} onChange={(event) => setSkillText(event.target.value)}>
            {options.map((option) => (
              <option key={option.value} value={option.value} disabled={option.disabled}>{option.label}</option>
            ))}
          </select>
        </label>
        <label className="field-label">
          HP 下限（可选）
          <input value={hpFloorText} inputMode="decimal" placeholder="如 0.3，剩余 30% 时停止" disabled={disabled}
            onChange={(event) => setHpFloorText(event.target.value)} />
        </label>
      </div>
      {mode !== "objects" && regionValid && !combat && <p className="hint">
        开始时固定选区，左右各 {width}、上下各 {height} 像素。机器人按技能射程走位。
        {count !== null && count > 0 && `当前选区内可见 ${count} 只${selected.length ? "主攻" : ""}怪物。`}
      </p>}
      {count === 0 && !combat && <p className="hint warning">
        {nearest ? `选区内暂时没有${selected.length ? "主攻" : ""}怪物。最近一只相距横向 ${Math.ceil(nearest.x)}、纵向 ${Math.ceil(nearest.y)} 像素，建议扩大选区或先靠近。`
          : selected.length ? "当前未看到主攻怪物。若要等待刷新，请选择全图。" : "当前未看到怪物，请先前往有怪物的地方。"}
      </p>}
      {!skillText && targets && targets.autoSkillId === undefined && !unavailable && (
        <p className="hint warning">当前客户端未报告自动选技结果，请更新客户端后再使用自动战斗。</p>
      )}
      {unavailable && <p className="hint warning">{combatReason(unavailable)}</p>}
      {!regionValid && <p className="hint warning">半宽须为 16 至 2000 的整数，半高须为 16 至 1000 的整数。</p>}
      {!objectsValid && targets && !objectId && <p className="hint warning">当前没有可指定的怪物。</p>}
      {!hpValid && <p className="hint warning">HP 下限请填写 0 至 1 之间的数，或留空。</p>}
      <button disabled={!canStart}>开始战斗</button>
      {combat && <p className="hint" role="status">
        {phases[combat.phase] ?? "等待战斗状态"}{combat.reason ? `：${combatReason(combat.reason)}` : ""}
        {combat.mobIds && ` · 主攻：${mobTypeNames(combat.mobIds, types)}`}
        {combat.skillId > 0 && ` · ${skills.find((skill) => skill.id === combat.skillId)?.name ?? combat.skillId}`}
        {combat.targetId > 0 && ` · ${mobs.find((mob) => mob.objectId === combat.targetId)?.label ?? `怪物 ${combat.targetId}`}`}
        {` · 已请求攻击 ${combat.attacks} 次`}
        {combat.hits > 0 && ` · 观察到目标掉血 ${combat.hits} 次`}
      </p>}
    </form>
  );
}
