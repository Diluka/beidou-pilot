"use client";

import { useState } from "react";
import type { MoveKind } from "@/lib/contracts";
import type { MoveTargets } from "@/lib/quick-actions";

export type MovePreference = {
  avoidDamage?: boolean;
  skillId?: number;
  proximityRange?: number;
};

function positiveInteger(text: string): number | null {
  if (!/^[0-9]{1,10}$/.test(text.trim())) return null;
  const value = Number(text);
  return Number.isSafeInteger(value) && value > 0 ? value : null;
}

export default function MoveForm({ disabled, targets, run }: {
  disabled: boolean;
  targets: MoveTargets | null;
  run: (kind: MoveKind, target: string, preference?: MovePreference) => void;
}) {
  const [selected, setSelected] = useState("");
  const [avoidDamage, setAvoidDamage] = useState(false);
  const [skillText, setSkillText] = useState("");
  const [proximityText, setProximityText] = useState("");
  const skills = targets?.skills ?? [];
  const options = targets?.options ?? [];
  const first = options.length > 0 ? `${options[0].kind}:${options[0].target}` : "";
  const value = options.some((option) => `${option.kind}:${option.target}` === selected) ? selected : first;
  const current = options.find((option) => `${option.kind}:${option.target}` === value) ?? null;
  const skillId = skillText === "" ? null : positiveInteger(skillText);
  const proximityRange = positiveInteger(proximityText);
  const preferenceValid = !avoidDamage ||
    (skillText === "" && proximityText.trim() === "") ||
    (skillId !== null && (proximityText.trim() === "" ? true : proximityRange !== null));

  function submit() {
    if (!current) return;
    if (!avoidDamage) {
      run(current.kind, current.target);
      return;
    }
    const preference: MovePreference = { avoidDamage: true };
    if (skillId !== null) preference.skillId = skillId;
    if (proximityRange !== null) preference.proximityRange = proximityRange;
    run(current.kind, current.target, preference);
  }

  return (
    <form className="move-form" onSubmit={(event) => {
      event.preventDefault();
      if (!disabled && current && preferenceValid) submit();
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
          顺路清怪（尽量不掉血）
        </label>
        {avoidDamage && (
          <div className="preference-fields">
            <label className="field-label">
              技能
              <select value={skillText} disabled={disabled}
                onChange={(event) => setSkillText(event.target.value)}>
                <option value="">不指定</option>
                {skills.map((skill) => (
                  <option key={skill.id} value={String(skill.id)}>
                    {skill.name}（{skill.id}）· Lv {skill.level}
                  </option>
                ))}
              </select>
            </label>
            <label className="field-label">
              代理射程
              <input value={proximityText} inputMode="numeric" placeholder="开发服可选" disabled={disabled}
                onChange={(event) => setProximityText(event.target.value)} />
            </label>
          </div>
        )}
        {!preferenceValid && <p className="hint warning">代理射程需要先选择技能。</p>}
      </div>
      <button disabled={disabled || !current || !preferenceValid}>前往</button>
    </form>
  );
}
